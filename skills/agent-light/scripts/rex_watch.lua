-- Prints agent states as JSON lines, for `rex do rex_watch.lua --all`.
-- With once=true it prints one snapshot and exits.
--
-- Records also carry msg and title, which can hold commands and conversation
-- text. They are left out here so that they never reach the caller.
local TERMINAL = "com.superlogical.terminal"

local function emit(message)
  print(rex.json.encode(message))
  io.stdout:flush()
end

local function record(r, id)
  return {
    id = id or "",
    state = r.state,
    kind = r.kind,
    app = r.effective_app or r.app,
    at = r.updated_at,
  }
end

local function snapshot()
  local list, err = rex.call("session.list")
  if err ~= nil then error("cannot list sessions", 0) end
  local blocks = {}
  for _, s in ipairs(list.sessions or {}) do
    local found, failed = rex.call("session.list_blocks", { session_id = s.session_id })
    -- A partial snapshot would say that the missing agents are gone.
    if failed ~= nil then error("cannot list blocks", 0) end
    for _, b in ipairs(found.blocks or {}) do
      if b.creator_name == TERMINAL then
        local status = rex.block.call(TERMINAL, "program_status",
          { session_id = s.session_id, block_id = b.block_id })
        local records = {}
        for _, r in ipairs((status or {}).records or {}) do
          records[#records + 1] = record(r, r.id)
        end
        if status then blocks[#blocks + 1] = { block = b.block_id, records = records } end
      end
    end
  end
  emit{ type = "snapshot", blocks = blocks }
end

rex.on("terminal.program_status_changed", function(ctx, ev)
  emit{ type = "status", block = ctx.block_id, record = record(ev.record, ev.id) }
end)

rex.on("terminal.program_status_removed", function(ctx, ev)
  emit{ type = "removed", block = ctx.block_id, ids = ev.ids }
end)

rex.on("block_closed", function(_, ev)
  emit{ type = "closed", block = ev.block_id }
end)

-- Until this file has run to its end, Rex drops events and lets it read only
-- the session it was started from. A timer runs after that. The handlers above
-- are needed too: without any, --all does not open the other sessions.
if rex.args.once then
  rex.after(0, function() rex.stop(pcall(snapshot) and 0 or 1) end)
  return
end

rex.after(0, snapshot)
-- Repairs a missed event, and tells the caller that this script is alive.
rex.every(60, snapshot)
