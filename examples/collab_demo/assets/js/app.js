import { Editor, Extension } from "@tiptap/core"
import StarterKit from "@tiptap/starter-kit"
import { collab, sendableSteps, receiveTransaction, getVersion } from "prosemirror-collab"
import { Step } from "prosemirror-transform"
import { Socket } from "phoenix"

// Wrap prosemirror-collab's raw Plugin as a Tiptap Extension so it
// actually gets registered on the editor state.
const Collaboration = Extension.create({
  name: "collaboration",
  addOptions() {
    return { version: 0, clientID: null }
  },
  addProseMirrorPlugins() {
    return [collab({ version: this.options.version, clientID: this.options.clientID })]
  },
})

function createEditor(elementId, statusId, clientID) {
  const statusEl = document.getElementById(statusId)
  if (!statusEl) return

  const socket = new Socket("/socket", {})
  const channel = socket.channel("doc:main", {})

  let editor = null
  let joined = false
  let sending = false
  let catchingUp = false
  let pendingBatch = null
  let retryTimer = null
  let retryAttempt = 0

  function setStatus(text, color) {
    statusEl.textContent = text
    statusEl.style.color = color
  }

  function clearRetryTimer() {
    if (retryTimer !== null) {
      clearTimeout(retryTimer)
      retryTimer = null
    }
  }

  function scheduleRetry(fn, baseDelayMs = 1000) {
    clearRetryTimer()
    const delay = Math.min(baseDelayMs * Math.pow(2, retryAttempt), 10000)
    retryAttempt += 1
    retryTimer = setTimeout(() => {
      retryTimer = null
      fn()
    }, delay)
  }

  function generateIdempotencyKey() {
    if (typeof crypto !== "undefined" && typeof crypto.randomUUID === "function") {
      return crypto.randomUUID()
    }
    return `${clientID}-${Date.now()}-${Math.random().toString(36).slice(2, 10)}`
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
      element: document.getElementById(elementId),
      extensions: [
        StarterKit.configure({ history: false }),
        Collaboration.configure({ version, clientID }),
      ],
      content: doc,
      onTransaction: ({ transaction }) => {
        if (transaction.docChanged) trySend()
      },
    })

    if (wasFocused) {
      editor.commands.focus("end")
    }
  }

  function applyRemoteSteps(targetVersion, rawSteps, rawClientIDs) {
    if (!editor || !Array.isArray(rawSteps) || !Array.isArray(rawClientIDs)) {
      return "noop"
    }

    const currentVersion = getVersion(editor.state)
    if (targetVersion <= currentVersion) return "noop"

    const batchStart = targetVersion - rawSteps.length
    if (batchStart > currentVersion) {
      return "gap"
    }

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
    if (!editor || !joined || catchingUp) return

    catchingUp = true
    clearRetryTimer()
    const localVersion = getVersion(editor.state)

    channel
      .push("steps_since", { version: localVersion })
      .receive("ok", (res) => {
        catchingUp = false
        retryAttempt = 0
        if (!editor) return

        const steps = Array.isArray(res.steps) ? res.steps : []
        const clientIDs = Array.isArray(res.clientIDs) ? res.clientIDs : []
        const targetVersion =
          typeof res.version === "number" ? res.version : localVersion + steps.length

        try {
          if (steps.length > 0) {
            const outcome = applyRemoteSteps(targetVersion, steps, clientIDs)
            if (outcome === "gap") {
              if (fallbackSnapshot && fallbackSnapshot.doc && typeof fallbackSnapshot.version === "number") {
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
          if (fallbackSnapshot && fallbackSnapshot.doc && typeof fallbackSnapshot.version === "number") {
            mountEditor(fallbackSnapshot.doc, fallbackSnapshot.version)
          }
        }
      })
      .receive("error", (err) => {
        catchingUp = false
        if (err && err.reason === "history_unavailable") {
          if (err.doc && typeof err.version === "number") {
            mountEditor(err.doc, err.version)
            return
          }
          if (fallbackSnapshot && fallbackSnapshot.doc && typeof fallbackSnapshot.version === "number") {
            mountEditor(fallbackSnapshot.doc, fallbackSnapshot.version)
            return
          }
        }

        if (fallbackSnapshot && fallbackSnapshot.doc && typeof fallbackSnapshot.version === "number") {
          mountEditor(fallbackSnapshot.doc, fallbackSnapshot.version)
        } else {
          console.warn("Catch-up failed:", err)
        }
      })
      .receive("timeout", () => {
        catchingUp = false
        if (joined) {
          scheduleRetry(() => catchUp(fallbackSnapshot))
        }
      })
  }

  socket.onError(() => {
    joined = false
    sending = false
    catchingUp = false
    clearRetryTimer()
    setStatus("reconnecting...", "#f59e0b")
  })

  socket.onClose(() => {
    joined = false
    sending = false
    catchingUp = false
    clearRetryTimer()
    setStatus("disconnected", "#ef4444")
  })

  channel.onError(() => {
    joined = false
    sending = false
    catchingUp = false
    clearRetryTimer()
    setStatus("reconnecting...", "#f59e0b")
  })

  channel.onClose(() => {
    joined = false
    sending = false
    catchingUp = false
    clearRetryTimer()
    setStatus("disconnected", "#ef4444")
  })

  socket.connect()

  channel
    .join()
    .receive("ok", (data) => {
      joined = true
      sending = false
      catchingUp = false
      retryAttempt = 0
      clearRetryTimer()
      setStatus("connected", "#22c55e")

      if (!editor) {
        mountEditor(data.doc, data.version)
        return
      }

      const localVersion = getVersion(editor.state)
      if (typeof data.version === "number" && data.version < localVersion) {
        // Authority restarted or rewound; reload from fresh server snapshot
        mountEditor(data.doc, data.version)
      } else if (typeof data.version === "number" && data.version === localVersion) {
        // Already at server HEAD; preserve cursor and flush offline local edits
        setTimeout(trySend, 0)
      } else {
        // Rebase offline local edits onto missed steps without destroying the editor
        catchUp(data)
      }
    })
    .receive("error", (err) => {
      joined = false
      setStatus("error", "#ef4444")
      console.error("Join error:", err)
    })
    .receive("timeout", () => {
      joined = false
      setStatus("reconnecting...", "#f59e0b")
    })

  channel.on("doc_reset", (data) => {
    if (!data || !data.doc || typeof data.version !== "number") return
    mountEditor(data.doc, data.version)
  })

  channel.on("steps", (data) => {
    if (!editor || !data) return

    try {
      const outcome = applyRemoteSteps(data.version, data.steps, data.clientIDs)
      if (outcome === "gap") {
        catchUp(null)
      } else if (outcome === "applied") {
        setTimeout(trySend, 0)
      }
    } catch (e) {
      console.warn("Failed to apply remote steps:", e)
    }
  })

  function trySend() {
    if (!joined || sending || catchingUp || !editor) return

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
        clientID: clientID,
        idempotencyKey: batch.idempotencyKey,
      })
      .receive("ok", (reply) => {
        if (!editor || pendingBatch !== batch) return

        retryAttempt = 0
        const versionNow = getVersion(editor.state)

        if (typeof reply?.version === "number" && versionNow >= reply.version) {
          // Broadcast already confirmed our batch before phx_reply arrived
          pendingBatch = null
          sending = false
          setTimeout(trySend, 0)
        } else if (
          typeof reply?.version === "number" &&
          versionNow === batch.version &&
          reply.version === batch.version + batch.steps.length
        ) {
          // Confirm our accepted steps locally before releasing `sending`, eliminating
          // the race where phx_reply arrives ahead of the PubSub "steps" broadcast.
          try {
            const tr = receiveTransaction(
              editor.state,
              batch.steps,
              batch.steps.map(() => clientID)
            )
            editor.view.dispatch(tr)
          } catch (e) {
            console.warn("Local confirmation failed:", e)
          }
          pendingBatch = null
          sending = false
          setTimeout(trySend, 0)
        } else {
          // Unexpected version jump: keep `sending` locked while catching up from authority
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
                setTimeout(trySend, 50)
              }
            } catch (e) {
              console.warn("Rebase failed:", e)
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

        // Reset `sending` while keeping `pendingBatch` (and its idempotencyKey) intact
        // so the retry deduplicates safely if the server already committed this batch.
        sending = false
        if (joined) {
          scheduleRetry(trySend)
        }
      })
  }
}

// Initialize both editors when DOM is ready
document.addEventListener("DOMContentLoaded", () => {
  createEditor("editor-a", "status-a", "client-a-" + Math.random().toString(36).slice(2, 8))
  createEditor("editor-b", "status-b", "client-b-" + Math.random().toString(36).slice(2, 8))
})
