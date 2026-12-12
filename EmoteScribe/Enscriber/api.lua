-------------------------------------------------------------------------------
-- Enscriber -- by VfX / Bitwise1057
-------------------------------------------------------------------------------
local Internal = LibEnscriber.Internal
if not Internal.load then return end
local Enscriber = LibEnscriber

function Enscriber.GetVersion()
	return Internal.VERSION
end

-- Chat pipeline events. Callback signature is
--     ( event, text, chat_type, arg3, target )
-- Return nil to pass through, false to discard the message, or
-- `text, chat_type, arg3, target` to rewrite it.
--
--   CHAT_NEW       Fresh message, before it is split. Rewrite here if you are
--                  inserting text, so your insertion is accounted for by the
--                  splitter instead of overrunning the chunk limit.
--   CHAT_QUEUE     Each finished chunk, immediately before it is queued.
--   CHAT_POSTQUEUE Each chunk after queueing. Return values ignored.
--
-- All other events are notifications: every listener runs and return values
-- are ignored.
--
-- Register a callback for an Enscriber event. Returns true on success, false
-- if already registered. See Enscriber.lua for the full event list.
Enscriber.Listen         = Internal.Listen
Enscriber.StopListening  = Internal.StopListening
Enscriber.GetEventListeners = Internal.GetEventHooks

-- Splitting primitives, exposed so callers that render text themselves (rather
-- than sending it) can cut it the same way Enscriber would.
--   SplitLines( text )  -> array of lines, splitting on LF and literal "\n"
--   SplitMessage( text, chunk_size, [splitmark_start], [splitmark_end],
--                 [chunk_prefix], [chunk_suffix] ) -> array of chunks
Enscriber.SplitLines   = Internal.SplitLines
Enscriber.SplitMessage = Internal.SplitMessage

-- Override the chunk size for a given chat type. Pass nil to remove.
-- Use "OTHER" to override the default for all types.
-- Resolution order: overrides[type] > defaults[type] > overrides.OTHER > defaults.OTHER
Enscriber.SetChunkSizeOverride = Internal.SetChunkSizeOverride

-- Set the split markers added at the end/start of continued message chunks.
-- sticky=true persists for all future messages; false applies once only.
-- Pass nil to leave a value unchanged, false to clear it.
Enscriber.SetSplitmarks = Internal.SetSplitmarks
Enscriber.GetSplitmarks = Internal.GetSplitmarks

-- Wrap every chunk of the next message in a prefix/suffix. Applies once and
-- resets itself. Pass nil to leave a value unchanged, false to clear it.
Enscriber.SetPadding = Internal.SetPadding
Enscriber.GetPadding = Internal.GetPadding

-- Attach addon-message metadata to the next non-queued message, delivered
-- immediately ahead of it so the receiver can identify the chat message.
--   AddMetadata( prefix, text, [perchunk] )
--   AddMetadata( function, arg, [perchunk] )  -- must return bytes sent
Enscriber.AddMetadata = Internal.AddMetadata

-- Send a chat message through the Enscriber pipeline. Enscriber does not hook
-- the SendChatMessage global (keeping it untainted), so addons that want their
-- own outgoing messages split, padded and tagged must call this instead.
Enscriber.SendChatMessage = Internal.SendChatMessage

-- Queue state queries.
Enscriber.AnyChannelsBusy = Internal.AnyChannelsBusy
Enscriber.SendingActive   = Internal.SendingActive

-- Returns Enscriber's measured latency in seconds.
Enscriber.GetLatency = Internal.GetLatency

-- Returns available bandwidth as a percentage (max 50 during combat lockdown).
Enscriber.ThrottlerHealth = Internal.ThrottlerHealth

-- Returns true if the throttler is currently waiting through a delay.
Enscriber.ThrottlerActive = Internal.ThrottlerActive

-- Hide/show the system throttle error message in chat.
Enscriber.HideFailureMessages = Internal.HideFailureMessages

-- Timer helpers with slot-based management.
-- mode: "push" (reset), "ignore" (skip if running), "duplicate", "cooldown"
Enscriber.Timer_Start  = Internal.Timer_Start
Enscriber.Timer_Cancel = Internal.Timer_Cancel

-- Enable or disable debug logging to chat.
function Enscriber.Debug( setting )
	if setting == nil then setting = true end
	if setting == false then setting = nil end
	Enscriber.Internal.debug_mode = setting
end
