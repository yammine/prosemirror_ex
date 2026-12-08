import { Socket } from "phoenix"
import { LiveSocket } from "phoenix_live_view"
import { Editor, Extension } from "@tiptap/core"
import StarterKit from "@tiptap/starter-kit"
import Link from "@tiptap/extension-link"
import Underline from "@tiptap/extension-underline"
import TaskList from "@tiptap/extension-task-list"
import TaskItem from "@tiptap/extension-task-item"
import Table from "@tiptap/extension-table"
import TableRow from "@tiptap/extension-table-row"
import TableCell from "@tiptap/extension-table-cell"
import TableHeader from "@tiptap/extension-table-header"
import Highlight from "@tiptap/extension-highlight"
import Image from "@tiptap/extension-image"
import Mention from "@tiptap/extension-mention"
import { collab, sendableSteps, receiveTransaction, getVersion } from "prosemirror-collab"
import { history, undo, redo } from "prosemirror-history"
import { keymap } from "prosemirror-keymap"
import { Step } from "prosemirror-transform"

const CollaborationAndHistory = Extension.create({
  name: "collaborationAndHistory",
  addOptions() {
    return { version: 0, clientID: null }
  },
  addProseMirrorPlugins() {
    return [
      history(),
      keymap({
        "Mod-z": undo,
        "Mod-y": redo,
        "Shift-Mod-z": redo,
      }),
      collab({ version: this.options.version, clientID: this.options.clientID }),
    ]
  },
})

function mountCollabClient(rootEl) {
  const room = rootEl.dataset.room || "v1-launch-spec"
  const prefix = rootEl.dataset.clientPrefix || "client"
  const clientID = `${prefix}-${Math.random().toString(36).slice(2, 6)}`

  const statusEl = rootEl.querySelector('[data-role="status"]')
  const offlineBtn = rootEl.querySelector('[data-role="offline-toggle"]')
  const toolbarEl = rootEl.querySelector('[data-role="toolbar"]')
  const editorMount = rootEl.querySelector('[data-role="editor"]')

  const socket = new Socket("/socket", {})
  let channel = null
  let editor = null
  let joined = false
  let manualOffline = false
  let sending = false
  let catchingUp = false
  let pendingBatch = null
  let retryTimer = null
  let retryAttempt = 0
  let destroyed = false

  function setStatus(text, tone) {
    if (!statusEl) return
    statusEl.textContent = text
    statusEl.dataset.tone = tone
  }

  function clearRetryTimer() {
    if (retryTimer !== null) {
      clearTimeout(retryTimer)
      retryTimer = null
    }
  }

  function scheduleRetry(fn, baseDelayMs = 800) {
    clearRetryTimer()
    const delay = Math.min(baseDelayMs * Math.pow(2, retryAttempt), 8000)
    retryAttempt += 1
    retryTimer = setTimeout(() => {
      retryTimer = null
      if (!destroyed && !manualOffline) fn()
    }, delay)
  }

  function generateIdempotencyKey() {
    if (typeof crypto !== "undefined" && typeof crypto.randomUUID === "function") {
      return crypto.randomUUID()
    }
    return `${clientID}-${Date.now()}-${Math.random().toString(36).slice(2, 10)}`
  }

  function updateToolbarState() {
    if (!toolbarEl || !editor) return
    const states = {
      bold: editor.isActive("bold"),
      italic: editor.isActive("italic"),
      underline: editor.isActive("underline"),
      strike: editor.isActive("strike"),
      highlight: editor.isActive("highlight"),
      code: editor.isActive("code"),
      h2: editor.isActive("heading", { level: 2 }),
      bulletList: editor.isActive("bulletList"),
      taskList: editor.isActive("taskList"),
    }
    toolbarEl.querySelectorAll("button[data-cmd]").forEach((btn) => {
      const cmd = btn.dataset.cmd
      if (cmd in states) {
        btn.classList.toggle("is-active", Boolean(states[cmd]))
      }
    })
  }

  function mountEditor(doc, version) {
    const wasFocused = Boolean(editor && editor.isFocused)

    clearRetryTimer()
    sending = false
    catchingUp = false
    pendingBatch = null
    retryAttempt = 0

    if (editor) {
      editor.destroy()
      editor = null
    }

    editor = new Editor({
      element: editorMount,
      extensions: [
        StarterKit.configure({ history: false }),
        Link.configure({ openOnClick: false }),
        Underline,
        TaskList,
        TaskItem.configure({ nested: true }),
        Table.configure({ resizable: false }),
        TableRow,
        TableCell,
        TableHeader,
        Highlight.configure({ multicolor: true }),
        Image.configure({ inline: true }),
        Mention,
        CollaborationAndHistory.configure({ version, clientID }),
      ],
      editorProps: {
        attributes: {
          spellcheck: "false",
        },
      },
      content: doc,
      onSelectionUpdate: () => updateToolbarState(),
      onTransaction: ({ transaction }) => {
        updateToolbarState()
        if (transaction.docChanged) {
          if (manualOffline) {
            const sendable = sendableSteps(editor.state)
            const queued = sendable ? sendable.steps.length : 0
            setStatus(`offline (${queued} queued)`, "offline")
          } else {
            trySend()
          }
        }
      },
    })

    updateToolbarState()
    if (wasFocused) editor.commands.focus("end")
  }

  function applyRemoteSteps(targetVersion, rawSteps, rawClientIDs) {
    if (!editor || !Array.isArray(rawSteps) || !Array.isArray(rawClientIDs)) return "noop"

    const currentVersion = getVersion(editor.state)
    if (targetVersion <= currentVersion) return "noop"

    const batchStart = targetVersion - rawSteps.length
    if (batchStart > currentVersion) return "gap"

    const offset = currentVersion - batchStart
    const newSteps = rawSteps.slice(offset)
    const newClientIDs = rawClientIDs.slice(offset)
    if (newSteps.length === 0) return "noop"

    const steps = newSteps.map((j) => Step.fromJSON(editor.schema, j))
    const tr = receiveTransaction(editor.state, steps, newClientIDs)
    editor.view.dispatch(tr)

    if (pendingBatch && getVersion(editor.state) > pendingBatch.version) {
      pendingBatch = null
      sending = false
      retryAttempt = 0
    }

    return "applied"
  }

  function catchUp(fallbackSnapshot = null) {
    if (!editor || !joined || catchingUp || manualOffline || !channel) return

    catchingUp = true
    clearRetryTimer()
    const localVersion = getVersion(editor.state)

    channel
      .push("steps_since", { version: localVersion })
      .receive("ok", (res) => {
        catchingUp = false
        retryAttempt = 0
        if (!editor || destroyed) return

        const steps = Array.isArray(res.steps) ? res.steps : []
        const clientIDs = Array.isArray(res.clientIDs) ? res.clientIDs : []
        const targetVersion =
          typeof res.version === "number" ? res.version : localVersion + steps.length

        try {
          if (steps.length > 0) {
            const outcome = applyRemoteSteps(targetVersion, steps, clientIDs)
            if (outcome === "gap") {
              if (fallbackSnapshot?.doc && typeof fallbackSnapshot.version === "number") {
                mountEditor(fallbackSnapshot.doc, fallbackSnapshot.version)
                return
              }
              setTimeout(() => catchUp(fallbackSnapshot), 50)
              return
            }
          }
          setTimeout(trySend, 0)
        } catch (e) {
          console.warn("Failed to apply catch-up steps:", e)
          if (fallbackSnapshot?.doc && typeof fallbackSnapshot.version === "number") {
            mountEditor(fallbackSnapshot.doc, fallbackSnapshot.version)
          }
        }
      })
      .receive("error", (err) => {
        catchingUp = false
        if (err?.reason === "history_unavailable" && err.doc && typeof err.version === "number") {
          mountEditor(err.doc, err.version)
          return
        }
        if (fallbackSnapshot?.doc && typeof fallbackSnapshot.version === "number") {
          mountEditor(fallbackSnapshot.doc, fallbackSnapshot.version)
        }
      })
      .receive("timeout", () => {
        catchingUp = false
        if (joined && !manualOffline) scheduleRetry(() => catchUp(fallbackSnapshot))
      })
  }

  function trySend() {
    if (!joined || manualOffline || sending || catchingUp || !editor || !channel) return

    const currentVersion = getVersion(editor.state)
    if (pendingBatch && pendingBatch.version !== currentVersion) {
      pendingBatch = null
    }

    let batch = pendingBatch
    if (!batch) {
      let sendable
      try {
        sendable = sendableSteps(editor.state)
      } catch (_e) {
        return
      }
      if (!sendable) return

      batch = {
        version: sendable.version,
        steps: sendable.steps,
        stepsJSON: sendable.steps.map((s) => s.toJSON()),
        idempotencyKey: generateIdempotencyKey(),
      }
      pendingBatch = batch
    }

    sending = true
    clearRetryTimer()

    channel
      .push("steps", {
        version: batch.version,
        steps: batch.stepsJSON,
        clientID,
        idempotencyKey: batch.idempotencyKey,
      })
      .receive("ok", (reply) => {
        if (!editor || destroyed || pendingBatch !== batch) return
        retryAttempt = 0
        const versionNow = getVersion(editor.state)

        if (typeof reply?.version === "number" && versionNow >= reply.version) {
          pendingBatch = null
          sending = false
          setTimeout(trySend, 0)
        } else if (
          typeof reply?.version === "number" &&
          versionNow === batch.version &&
          reply.version === batch.version + batch.steps.length
        ) {
          try {
            const tr = receiveTransaction(
              editor.state,
              batch.steps,
              batch.steps.map(() => clientID)
            )
            editor.view.dispatch(tr)
          } catch (e) {
            console.warn("Local confirm failed:", e)
          }
          pendingBatch = null
          sending = false
          setTimeout(trySend, 0)
        } else {
          pendingBatch = null
          sending = false
          catchUp(null)
        }
      })
      .receive("error", (data) => {
        if (pendingBatch !== batch) return
        sending = false
        pendingBatch = null
        retryAttempt = 0

        if (!data || !editor) return

        if (data.reason === "version_mismatch") {
          if (Array.isArray(data.steps) && Array.isArray(data.clientIDs)) {
            try {
              const targetVersion =
                typeof data.version === "number"
                  ? data.version
                  : getVersion(editor.state) + data.steps.length
              const outcome = applyRemoteSteps(targetVersion, data.steps, data.clientIDs)
              if (outcome === "gap") {
                catchUp(null)
              } else {
                setTimeout(trySend, 30)
              }
            } catch (e) {
              console.warn("Rebase failed:", e)
              catchUp(null)
            }
          } else {
            catchUp(null)
          }
        } else if (data.reason === "history_unavailable") {
          if (data.doc && typeof data.version === "number") {
            mountEditor(data.doc, data.version)
          } else {
            catchUp(null)
          }
        } else {
          console.warn("Step push rejected:", data)
        }
      })
      .receive("timeout", () => {
        if (pendingBatch !== batch) return
        sending = false
        if (joined && !manualOffline) scheduleRetry(trySend)
      })
  }

  function joinChannel() {
    if (channel) {
      channel.leave()
      channel = null
    }

    channel = socket.channel(`doc:studio:${room}`, {})

    channel.onError(() => {
      joined = false
      sending = false
      catchingUp = false
      if (!manualOffline) setStatus("reconnecting...", "warn")
    })

    channel.onClose(() => {
      joined = false
      sending = false
      catchingUp = false
      if (!manualOffline) setStatus("disconnected", "offline")
    })

    channel.on("doc_reset", (data) => {
      if (!data?.doc || typeof data.version !== "number" || manualOffline) return
      mountEditor(data.doc, data.version)
    })

    channel.on("steps", (data) => {
      if (!editor || !data || manualOffline) return
      try {
        const outcome = applyRemoteSteps(data.version, data.steps, data.clientIDs)
        if (outcome === "gap") {
          catchUp(null)
        } else if (outcome === "applied") {
          setTimeout(trySend, 0)
        }
      } catch (e) {
        console.warn("Failed to apply remote steps:", e)
        catchUp(null)
      }
    })

    channel
      .join()
      .receive("ok", (data) => {
        if (destroyed || manualOffline) return
        joined = true
        sending = false
        catchingUp = false
        retryAttempt = 0
        clearRetryTimer()
        setStatus("connected", "online")

        if (!editor) {
          mountEditor(data.doc, data.version)
          return
        }

        const localVersion = getVersion(editor.state)
        if (typeof data.version === "number" && data.version < localVersion) {
          mountEditor(data.doc, data.version)
        } else if (typeof data.version === "number" && data.version === localVersion) {
          setTimeout(trySend, 0)
        } else {
          catchUp(data)
        }
      })
      .receive("error", (err) => {
        joined = false
        setStatus("error", "offline")
        console.error("Studio join error:", err)
      })
  }

  socket.onError(() => {
    joined = false
    sending = false
    catchingUp = false
    if (!manualOffline) setStatus("reconnecting...", "warn")
  })

  socket.connect()
  joinChannel()

  // Toolbar command wiring
  const onToolbarClick = (ev) => {
    const btn = ev.target.closest("button[data-cmd]")
    if (!btn || !editor) return
    ev.preventDefault()

    const cmd = btn.dataset.cmd
    const chain = editor.chain().focus()
    switch (cmd) {
      case "bold":
        chain.toggleBold().run()
        break
      case "italic":
        chain.toggleItalic().run()
        break
      case "underline":
        chain.toggleUnderline().run()
        break
      case "strike":
        chain.toggleStrike().run()
        break
      case "highlight":
        chain.toggleHighlight({ color: "#fef08a" }).run()
        break
      case "code":
        chain.toggleCode().run()
        break
      case "h2":
        chain.toggleHeading({ level: 2 }).run()
        break
      case "bulletList":
        chain.toggleBulletList().run()
        break
      case "taskList":
        chain.toggleTaskList().run()
        break
      case "undo":
        undo(editor.state, editor.view.dispatch)
        editor.view.focus()
        break
      case "redo":
        redo(editor.state, editor.view.dispatch)
        editor.view.focus()
        break
    }
    updateToolbarState()
  }

  const onOfflineToggle = () => {
    manualOffline = !manualOffline
    if (manualOffline) {
      joined = false
      sending = false
      catchingUp = false
      clearRetryTimer()
      if (channel) {
        channel.leave()
        channel = null
      }
      setStatus("offline (local queue)", "offline")
      offlineBtn.textContent = "Reconnect"
      offlineBtn.classList.add("is-offline")
      rootEl.classList.add("editor-offline")
    } else {
      setStatus("rebasing...", "warn")
      offlineBtn.textContent = "Go Offline"
      offlineBtn.classList.remove("is-offline")
      rootEl.classList.remove("editor-offline")
      joinChannel()
    }
  }

  toolbarEl?.addEventListener("click", onToolbarClick)
  offlineBtn?.addEventListener("click", onOfflineToggle)

  return {
    destroy() {
      destroyed = true
      clearRetryTimer()
      toolbarEl?.removeEventListener("click", onToolbarClick)
      offlineBtn?.removeEventListener("click", onOfflineToggle)
      if (channel) channel.leave()
      socket.disconnect()
      if (editor) editor.destroy()
    },
  }
}

const Hooks = {
  TiptapStudioEditor: {
    mounted() {
      this._studio = mountCollabClient(this.el)
    },
    destroyed() {
      if (this._studio) {
        this._studio.destroy()
        this._studio = null
      }
    },
  },
}

const csrfToken = document.querySelector("meta[name='csrf-token']")?.getAttribute("content")
const liveSocket = new LiveSocket("/live", Socket, {
  params: { _csrf_token: csrfToken },
  hooks: Hooks,
})

liveSocket.connect()
window.liveSocket = liveSocket
