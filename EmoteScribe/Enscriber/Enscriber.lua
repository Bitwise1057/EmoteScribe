-------------------------------------------------------------------------------
-- Enscriber -- by VfX / Bitwise1057
-------------------------------------------------------------------------------
-- Allows SendChatMessage and related APIs to accept messages larger than 255
-- characters, splitting them automatically. Provides a robust queue system
-- that verifies delivery and retries on server throttle errors.
-------------------------------------------------------------------------------

local VERSION = 2

if IsLoggedIn() then
   error( "Enscriber can't be loaded on demand!" )
end

local Me

if LibEnscriber then
   Me = LibEnscriber.Internal
   if Me.VERSION >= VERSION then
      Me.load = false
      return
   end
else
   LibEnscriber = { Internal = {} }
   Me = LibEnscriber.Internal
end

Me.VERSION = VERSION
Me.load    = true

-------------------------------------------------------------------------------
-- Queue internals
-- Queue 1: SAY, EMOTE, YELL, BN_WHISPER  (confirmed via chat echo)
-- Queue 2: GUILD, OFFICER, CLUB          (confirmed via club events)
-- Queue 3: CLUBEDIT, CLUBDELETE          (confirmed via CLUB_MESSAGE_UPDATED)
Me.chat_queue    = {}
Me.channels_busy = {}
Me.message_id    = 1
Me.NUM_CHANNELS  = 3

local QUEUED_TYPES = {
   SAY        = 1;
   EMOTE      = 1;
   YELL       = 1;
   BN_WHISPER = 1;
   GUILD      = 2;
   OFFICER    = 2;
   CLUB       = 2;
   CLUBEDIT   = 3;
   CLUBDELETE = 3;
}

if not C_Club then
   QUEUED_TYPES.GUILD   = nil
   QUEUED_TYPES.OFFICER = nil
end

-------------------------------------------------------------------------------
-- Event system — simplified flat listener table.
-- Internal code calls Me.FireEvent(name, ...) which iterates listeners.
-- External addons use Listen/StopListening via api.lua.
Me.event_hooks = {
   -- Chat pipeline (filter chains -- see FireEventEx for return semantics).
   CHAT_NEW       = {};  -- Fresh message, before splitting. Can rewrite/block.
   CHAT_QUEUE     = {};  -- Each chunk, before queueing. Can rewrite/block.
   CHAT_POSTQUEUE = {};  -- Each chunk, after queueing. Return value ignored.
   SEND_START     = {};  -- Queue became active.
   SEND_FAIL      = {};  -- Server throttle detected, will retry.
   SEND_RECOVER   = {};  -- Retrying after failure.
   SEND_DEATH     = {};  -- Queue timed out, hard reset.
   SEND_CONFIRMED = {};  -- Server echo confirmed a queued message.
   SEND_DONE      = {};  -- Queue emptied, back to idle.
   THROTTLER_START = {}; -- Throttler inserted a bandwidth delay.
   THROTTLER_STOP  = {}; -- Throttler finished all delayed sends.
   ENCOUNTER_LOCKDOWN_START = {};
   ENCOUNTER_LOCKDOWN_END   = {};
}

Me.channel_failures = {}
Me.FAILURE_LIMIT    = 5

Me.CHAT_TIMEOUT       = 10.0
Me.CHAT_THROTTLE_WAIT = 3.0

Me.default_chunk_sizes = { OTHER = 255 }
Me.chunk_size_overrides = {}

Me.latency           = 0.1
Me.latency_recording = nil

Me.hide_failure_messages = true

Me.splitmark_start   = "»"
Me.splitmark_end     = "»"
Me.handle_rp_syntax  = true

-- Per-message chunk padding, applied to every chunk of the next message only.
-- Set via SetPadding, cleared by ResetState. See SplitMessage.
Me.chunk_prefix = nil
Me.chunk_suffix = nil

-- Addon-message metadata coupled to the next non-queued message. Flat list of
-- {prefix_or_function, text_or_arg, perchunk} triples. See AddMetadata.
Me.metadata = Me.metadata or {}

-- Re-entrancy stack for the filter chain, so a listener that spawns a new
-- message can resume the chain after itself instead of re-entering at 1.
Me.hook_stack = {}

Me.chat_replacement_patterns = {
   -- Protect chat links from being split mid-link.
   -- Supports |cff (hex), |cn (named), and |cnIQ (item quality) color codes.
   "(|c[fn][^|]*|H[^|]+|h(.-)|h|r)";
}

-------------------------------------------------------------------------------
Me.frame = Me.frame or CreateFrame( "Frame" )
Me.frame:UnregisterAllEvents()
Me.frame:RegisterEvent( "PLAYER_LOGIN" )

Me.continue_frame_label = "Press enter to continue."

-------------------------------------------------------------------------------
function Me.OnLogin()
   C_Timer.After( 0.01, Me.AddCompatibilityLayers )
   Me.PLAYER_GUID = UnitGUID("player")
   Me.SetupContinueFrame()

   Me.frame:RegisterEvent( "CHAT_MSG_SAY"   )
   Me.frame:RegisterEvent( "CHAT_MSG_EMOTE" )
   Me.frame:RegisterEvent( "CHAT_MSG_YELL"  )

   if C_Club then
      Me.frame:RegisterEvent( "CLUB_MESSAGE_ADDED"          )
      Me.frame:RegisterEvent( "CHAT_MSG_COMMUNITIES_CHANNEL")
      Me.frame:RegisterEvent( "CHAT_MSG_GUILD"              )
      Me.frame:RegisterEvent( "CHAT_MSG_OFFICER"            )
      Me.frame:RegisterEvent( "CLUB_ERROR"                  )
      Me.frame:RegisterEvent( "CLUB_MESSAGE_UPDATED"        )
   end

   Me.frame:RegisterEvent( "CHAT_MSG_BN_WHISPER_INFORM"          )
   Me.frame:RegisterEvent( "CHAT_MSG_BN_WHISPER_PLAYER_OFFLINE"  )
   Me.frame:RegisterEvent( "CHAT_MSG_SYSTEM"                     )
   Me.frame:RegisterEvent( "ADDON_ACTION_BLOCKED"                )
   Me.frame:RegisterEvent( "ENCOUNTER_START"                     )
   Me.frame:RegisterEvent( "ENCOUNTER_END"                       )
   Me.frame:RegisterEvent( "PLAYER_LEAVING_WORLD"                )

   local AddFilter = ChatFrameUtil and ChatFrameUtil.AddMessageEventFilter
                     or ChatFrame_AddMessageEventFilter
   AddFilter( "CHAT_MSG_SYSTEM", function( _, _, msg, sender )
      if Me.hide_failure_messages and msg == ERR_CHAT_THROTTLED then
         return true
      end
   end)

   Me.DebugLog( "Initialized." )
end

-------------------------------------------------------------------------------
-- Continue-prompt frame. Overlays the editbox with "Press enter to continue."
-- when the throttler needs a hardware event to dispatch chunk[2+] of
-- SAY/EMOTE/YELL messages.
function Me.SetupContinueFrame()
   Me.continue_frame = Me.continue_frame or CreateFrame( "Frame", nil, UIParent )
   Me.continue_frame:Hide()
   Me.continue_frame:SetScript( "OnUpdate", function( self )
      -- Only re-anchor when the active editbox changes; anchors are
      -- relative, so the overlay follows the editbox on its own otherwise.
      local editbox = LAST_ACTIVE_CHAT_EDIT_BOX
      if editbox and editbox ~= self.anchored_to then
         self:SetAllPoints( editbox )
         self.anchored_to = editbox
      end
   end)
   Me.continue_frame.text = Me.continue_frame.text
                            or Me.continue_frame:CreateFontString()
   local text = Me.continue_frame.text
   text:SetFontObject( GameFontNormal )
   text:SetAllPoints()
end

function Me.ShowContinueFrame()
   Me.continue_frame:Show()
   Me.continue_frame.text:SetText( Me.continue_frame_label )
end

function Me.HideContinueFrame()
   Me.continue_frame:Hide()
end

function Me.OnOpenChat( ... )
   if Me.TryContinuePrompt() then
      if ACTIVE_CHAT_EDIT_BOX and ACTIVE_CHAT_EDIT_BOX.text ~= "/" then
         ACTIVE_CHAT_EDIT_BOX:Hide()
      end
      if CHAT_FOCUS_OVERRIDE then
         CHAT_FOCUS_OVERRIDE:ClearFocus()
      end
   end
end

function Me.TryContinuePrompt()
   if Me.prompt_continue and Me.ThrottlerHealth() > 30 then
      Me.prompt_continue = false
      Me.HideContinueFrame()
      Me.PipeThrottlerKeystroke()
      return true
   end
end

function Me.PromptForContinue()
   Me.prompt_continue = true
   Me.ShowContinueFrame()
end

-------------------------------------------------------------------------------
function Me.OnGameEvent( frame, event, ... )
   if event == "CHAT_MSG_SAY" or event == "CHAT_MSG_EMOTE"
                                             or event == "CHAT_MSG_YELL" then
      Me.TryConfirm( event:sub( 10 ), select( 12, ... ) )
   elseif event == "CLUB_MESSAGE_ADDED" then
      Me.OnClubMessageAdded( event, ... )
   elseif event == "CHAT_MSG_GUILD" or event == "CHAT_MSG_OFFICER" then
      Me.OnChatMsgGuildOfficer( event, ... )
   elseif event == "CHAT_MSG_COMMUNITIES_CHANNEL" then
      Me.OnChatMsgCommunitiesChannel( event, ... )
   elseif event == "CHAT_MSG_BN_WHISPER_INFORM" then
      Me.TryConfirm( "BN_WHISPER", Me.PLAYER_GUID )
   elseif event == "CLUB_ERROR" then
      Me.OnClubError( event, ... )
   elseif event == "CLUB_MESSAGE_UPDATED" then
      Me.OnClubMessageUpdated( event, ... )
   elseif event == "CHAT_MSG_BN_WHISPER_PLAYER_OFFLINE" then
      Me.OnChatMsgBnOffline( event, ... )
   elseif event == "CHAT_MSG_SYSTEM" then
      Me.OnChatMsgSystem( event, ... )
   elseif event == "ADDON_ACTION_BLOCKED" then
      Me.addon_action_blocked = true
   elseif event == "ENCOUNTER_START" then
      Me.FireEvent( "ENCOUNTER_LOCKDOWN_START" )
   elseif event == "ENCOUNTER_END" then
      Me.FireEvent( "ENCOUNTER_LOCKDOWN_END" )
   elseif event == "PLAYER_LEAVING_WORLD" then
      Me.FireEvent( "ENCOUNTER_LOCKDOWN_END" )
   elseif event == "PLAYER_LOGIN" then
      Me.OnLogin()
   end
end

Me.frame:SetScript( "OnEvent", Me.OnGameEvent )

function Me.HideFailureMessages( hide )
   Me.hide_failure_messages = hide
end

-------------------------------------------------------------------------------
-- Event system — flat listener model.
local function FindTableValue( table, value )
   for k, v in pairs( table ) do
      if v == value then return k end
   end
end

function Me.Listen( event, func )
   if not Me.event_hooks[event] then error( "Invalid event." ) end
   if FindTableValue( Me.event_hooks[event], func ) then return false end
   table.insert( Me.event_hooks[event], func )
   return true
end

function Me.StopListening( event, func )
   if not Me.event_hooks[event] then error( "Invalid event." ) end
   local index = FindTableValue( Me.event_hooks[event], func )
   if index then
      table.remove( Me.event_hooks[event], index )
      return true
   end
   return false
end

function Me.GetEventHooks( event )
   return Me.event_hooks[event]
end

function Me.FireEvent( event, ... )
   local hooks = Me.event_hooks[event]
   if not hooks then return end
   for i = 1, #hooks do
      local ok, err = pcall( hooks[i], event, ... )
      if not ok then
         Me.DebugLog( "Listener error:", err )
         -- Report through the standard error handler so a broken listener
         -- is visible (BugSack/BugGrabber) instead of failing silently.
         -- The pcall still isolates it from queue state.
         local handler = geterrorhandler and geterrorhandler()
         if handler then handler( err ) end
      end
   end
end

-- Chat pipeline events (CHAT_NEW, CHAT_QUEUE) run as a filter chain starting at
-- listener index `start`. Status events use FireEvent above instead, so their
-- listeners' return values are ignored and every listener always runs.
--
-- Return contract for filter listeners, matching the Gopher API that
-- third-party addons are written against:
--   nil            -> pass through untouched
--   false          -> cancel the chain and discard the message
--   a1, a2, ...    -> replace ALL args with the returned values
--
-- Returns the (possibly rewritten) args, or false if a listener cancelled.
function Me.FireEventEx( event, start, ... )
   local hooks = Me.event_hooks[event]
   if not hooks then return ... end
   start = start or 1

   local a1, a2, a3, a4, a5, a6 = ...
   for index = start, #hooks do
      Me.hook_stack[#Me.hook_stack+1] = index
      local ok, r1, r2, r3, r4, r5, r6 =
                       pcall( hooks[index], event, a1, a2, a3, a4, a5, a6 )
      Me.hook_stack[#Me.hook_stack] = nil

      if ok then
         if r1 == false then
            return false
         elseif r1 ~= nil then
            a1, a2, a3, a4, a5, a6 = r1, r2, r3, r4, r5, r6
         end
      else
         Me.DebugLog( "Listener error:", r1 )
      end
   end
   return a1, a2, a3, a4, a5, a6
end

-------------------------------------------------------------------------------
function Me.SetChunkSizeOverride( chat_type, chunk_size )
   Me.chunk_size_overrides[chat_type] = chunk_size
end

-- Resolution order: overrides[type] > defaults[type] > overrides.OTHER
--                                                   > defaults.OTHER
function Me.GetChunkSize( chat_type )
   return Me.chunk_size_overrides[chat_type]
          or Me.default_chunk_sizes[chat_type]
          or Me.chunk_size_overrides.OTHER
          or Me.default_chunk_sizes.OTHER
end

local function FalseIsNil( value )
   if value == false then return nil else return value end
end

function Me.SetSplitmarks( pre, post, sticky )
   local key_pre, key_post = "splitmark_start", "splitmark_end"
   if not sticky then
      key_pre  = key_pre  .. "_temp"
      key_post = key_post .. "_temp"
   end
   if pre  ~= nil then Me[key_pre]  = FalseIsNil( pre  ) end
   if post ~= nil then Me[key_post] = FalseIsNil( post ) end
end

function Me.GetSplitmarks( sticky )
   if sticky then
      return Me.splitmark_start, Me.splitmark_end
   else
      return Me.splitmark_start_temp, Me.splitmark_end_temp
   end
end

-------------------------------------------------------------------------------
-- Prefix/suffix wrapped around EVERY chunk of the next message, e.g.
-- SetPadding( "<", ">" ) turns a message into "<chunk one >" "<chunk two>".
-- Applies to the next message only and resets itself; pass false to clear a
-- value early, nil to leave it unchanged.
function Me.SetPadding( prefix, suffix )
   if prefix ~= nil then Me.chunk_prefix = FalseIsNil( prefix ) end
   if suffix ~= nil then Me.chunk_suffix = FalseIsNil( suffix ) end
end

function Me.GetPadding()
   return Me.chunk_prefix, Me.chunk_suffix
end

-------------------------------------------------------------------------------
-- Attach addon-message metadata to the next non-queued message (PARTY, RAID,
-- WHISPER etc). The client guarantees the addon message is received before the
-- chat message it was sent ahead of, which lets a receiver identify the chat
-- message before it renders it.
--
--   AddMetadata( prefix, text, perchunk )      -- SendAddonMessage form
--   AddMetadata( function, arg, perchunk )     -- callback form
--
-- The callback form is called instead of SendAddonMessage and must return the
-- number of bytes it sent, so the throttler can account for them.
-- `perchunk` re-sends the metadata ahead of every chunk rather than just the
-- first. Cleared by ResetState once the message is queued.
function Me.AddMetadata( prefix, text, perchunk )
   local m = Me.metadata
   m[#m+1] = prefix
   m[#m+1] = text
   m[#m+1] = perchunk
end

-------------------------------------------------------------------------------
-- Split text on newlines and literal "\n" sequences.
function Me.SplitLines( text )
   text = text:gsub( "\\n", "\n" )
   local lines = {}
   for line in text:gmatch( "[^\n]+" ) do
      table.insert( lines, line )
   end
   if #lines == 0 then lines[1] = "" end
   return lines
end

-------------------------------------------------------------------------------
-- Club hook function (this global is still replaced because it is not subject
-- to the same taint restrictions as SendChatMessage).
-- BN whispers are NOT hooked. They are intercepted at the editbox pre-send
-- callback as chat type "BN_WHISPER" and dispatched from the throttler via
-- C_BattleNet.SendWhisper. Replacing the BNSendWhisper global would re-enter
-- AddChat for chunk[1] after Blizzard's SendText fires.
function Me.ClubSendMessageHook( club_id, stream_id, message )
   Me.inside_hook = "CLUB"
   Me.AddChat( message, "CLUB", club_id, stream_id )
   Me.inside_hook = nil
end

local function GetGuildClub()
   for _, club in pairs( C_Club.GetSubscribedClubs() ) do
      if club.clubType == Enum.ClubType.Guild then return club.clubId end
   end
end

-------------------------------------------------------------------------------
function Me.ResetState()
   Me.splitmark_end_temp   = nil
   Me.splitmark_start_temp = nil
   Me.chunk_prefix         = nil
   Me.chunk_suffix         = nil
   wipe( Me.metadata )
end

-------------------------------------------------------------------------------
-- Main message processing entry point. Splits the message into chunks and
-- queues each chunk for delivery.
-- Returns true if the message was accepted, false if a CHAT_NEW listener
-- discarded it. `hook_start` resumes the CHAT_NEW chain at a given index, for
-- listeners that spawn a replacement message and don't want to re-enter
-- themselves.
function Me.AddChat( msg, chat_type, arg3, target, hook_start )
   msg = tostring( msg or "" )
   chat_type = (chat_type or "SAY"):upper()

   -- CHAT_NEW: listeners see the whole message before it is cut up, so they
   -- can insert or replace text without overrunning the chunk limit.
   local new_msg, new_type, new_arg3, new_target =
      Me.FireEventEx( "CHAT_NEW", hook_start, msg, chat_type, arg3, target )

   if new_msg == false then
      -- Discarded outright. If this came from the editbox, the editbox still
      -- holds the original text and Blizzard would send it, so cancel that.
      if Me.capturing_first_chunk then
         Me.capturing_first_chunk = false
         Me.editbox_cancel_send   = true
      end
      Me.ResetState()
      return false
   end

   msg       = new_msg
   chat_type = (new_type or chat_type):upper()
   arg3      = new_arg3
   target    = new_target

   -- A listener may have rerouted this to a different chat type than the one
   -- the editbox is set to (Cross RP does exactly this: EMOTE -> SAY). The
   -- editbox delivery path can't carry that, because Blizzard's SendText would
   -- send chunk[1] with the ORIGINAL type. Drop out of capture mode so every
   -- chunk goes through our own queue, and clear the editbox.
   if Me.capturing_first_chunk and chat_type ~= Me.editbox_chat_type then
      Me.capturing_first_chunk = false
      Me.editbox_cancel_send   = true
   end

   msg = Me.SplitLines( msg )

   local chunk_size = Me.GetChunkSize( chat_type )

   -- Reroute CHANNEL messages linked to community streams.
   if chat_type == "CHANNEL" then
      local _, channel_name,_, is_club = GetChannelName( target )
      if channel_name and is_club then
         local club_id, stream_id = channel_name:match( "Community:(%d+):(%d+)" )
         chat_type  = "CLUB"
         arg3       = tonumber(club_id)
         target     = tonumber(stream_id)
         chunk_size = Me.GetChunkSize( "CLUB" )
      end
   end

   for _, line in ipairs( msg ) do
      local chunks = Me.SplitMessage( line, chunk_size )
      for i = 1, #chunks do
         -- CHAT_QUEUE: listeners see each finished chunk and can rewrite it or
         -- return false to drop that chunk (Cross RP drops cross-faction
         -- whisper chunks here after rerouting them over Battle.net).
         local c_msg, c_type, c_arg3, c_target =
            Me.FireEventEx( "CHAT_QUEUE", nil, chunks[i], chat_type, arg3, target )

         if c_msg then
            c_type = (c_type or chat_type):upper()
            Me.QueueChat( c_msg, c_type, c_arg3, c_target )
            Me.FireEvent( "CHAT_POSTQUEUE", c_msg, c_type, c_arg3, c_target )
         end
      end
   end

   -- Every chunk was dropped by a CHAT_QUEUE listener, so nothing was ever
   -- captured for the editbox and the original text is still sitting in it.
   if Me.capturing_first_chunk and Me.editbox_first_chunk == nil then
      Me.capturing_first_chunk = false
      Me.editbox_cancel_send   = true
   end

   Me.ResetState()
   return true
end

-------------------------------------------------------------------------------
-- Programmatic send entry point.
--
-- Enscriber deliberately does NOT hook C_ChatInfo.SendChatMessage -- that
-- global is left clean so it never carries our taint into the secure chat
-- path. The cost is that a plain SendChatMessage() call from an addon bypasses
-- us entirely: no splitting, no padding, no metadata. Addons that want their
-- own outgoing messages to go through the pipeline call this instead.
--
-- Note this is NOT a hardware event, so hardware-restricted types (SAY, YELL,
-- CHANNEL) will raise the continue prompt rather than sending silently.
function Me.SendChatMessage( msg, chat_type, arg3, target )
   return Me.AddChat( msg, chat_type or "SAY", arg3, target )
end

-------------------------------------------------------------------------------
-- RP delimiter continuity helpers.
-- When a chunk boundary falls inside an open RP delimiter (e.g. " or *),
-- the closing symbol is appended to the outgoing chunk and the opening symbol
-- is prepended to the next chunk so the reader sees an unbroken context.
--
-- Delimiter table is sorted longest-open-first so "**" matches before "*".
local RP_SYNTAX_DELIMS = {
   { open = "**", close = "**" };
   { open = "((",  close = "))" };
   { open = "\"",  close = "\"" };
   { open = "*",   close = "*"  };
   { open = "(",   close = ")"  };
   { open = "<",   close = ">"  };
}

-- Walk 'text', pushing/popping 'stack' as delimiters open and close.
local function UpdateDelimStack( text, stack )
   local i = 1
   while i <= #text do
      local matched = false

      -- Check if the top of the stack's closer starts here.
      -- Guard against matching a shorter closer that is a prefix of a longer
      -- delimiter (e.g. don't close "*" when the text has "**").
      local top = stack[#stack]
      if top then
         local close = top.close
         if text:sub( i, i + #close - 1 ) == close then
            -- Make sure this isn't the prefix of a longer delimiter token.
            local is_prefix = false
            for _, delim in ipairs( RP_SYNTAX_DELIMS ) do
               if #delim.open > #close
                  and text:sub( i, i + #delim.open - 1 ) == delim.open then
                  is_prefix = true
                  break
               end
            end
            if not is_prefix then
               table.remove( stack )
               i = i + #close
               matched = true
            end
         end
      end

      if not matched then
         for _, delim in ipairs( RP_SYNTAX_DELIMS ) do
            if text:sub( i, i + #delim.open - 1 ) == delim.open then
               table.insert( stack, delim )
               i = i + #delim.open
               matched = true
               break
            end
         end
      end

      if not matched then
         -- Step over the full UTF-8 codepoint to avoid misaligning on
         -- multi-byte characters (e.g. em dash U+2014 = 3 bytes).
         local b = text:byte( i )
         if b >= 240 then
            i = i + 4
         elseif b >= 224 then
            i = i + 3
         elseif b >= 192 then
            i = i + 2
         else
            i = i + 1
         end
      end
   end
end

-- Append close symbols for all open delimiters (innermost first) to 'text'.
local function AppendClosers( text, stack )
   for i = #stack, 1, -1 do
      text = text .. stack[i].close
   end
   return text
end

-- Prepend open symbols for all open delimiters (outermost first) to 'text'.
local function PrependOpeners( text, stack )
   for i = 1, #stack do
      text = stack[i].open .. text
   end
   return text
end

-------------------------------------------------------------------------------
-- Split a message into chunks of chunk_size, preserving chat links and words.
function Me.SplitMessage( text, chunk_size, splitmark_start, splitmark_end,
                                                   chunk_prefix, chunk_suffix )
   chunk_size      = chunk_size or Me.default_chunk_sizes.OTHER
   chunk_prefix    = chunk_prefix or Me.chunk_prefix or ""
   chunk_suffix    = chunk_suffix or Me.chunk_suffix or ""
   splitmark_start = splitmark_start or Me.splitmark_start_temp
                                                   or Me.splitmark_start or ""
   splitmark_end   = splitmark_end or Me.splitmark_end_temp
                                                     or Me.splitmark_end or ""

   -- Padding eats into the budget: the wire limit applies to the padded chunk,
   -- so the text we cut has to be shorter by the padding length.
   local pad_len   = chunk_prefix:len() + chunk_suffix:len()

   if Me.debug_mode then
      Me.DebugLog( "SplitMessage called: text_len=", text:len(),
                   "chunk_size=", chunk_size )
      if text:find("|H") then
         Me.DebugLog( "Text contains item link!" )
         Me.DebugLog( "Raw text: " .. text:gsub("|", "||") )
      end
   end

   -- Replace chat links with fixed-width placeholders so splitting respects
   -- visible length rather than raw byte length (links can be very long).
   local replaced_links = {}
   for index, pattern in ipairs( Me.chat_replacement_patterns ) do
      text = text:gsub( pattern, function( link, textpart )
         if Me.debug_mode then
            Me.DebugLog( "Link matched: len=", link:len(),
                         "textpart_len=", textpart:len() )
            Me.DebugLog( "Link: " .. link:gsub("|", "||") )
         end
         replaced_links[index] = replaced_links[index] or {}
         table.insert( replaced_links[index], link )
         return "\001\002" .. index
                .. ("\002"):rep( textpart:len() - 4 ) .. "\003"
      end)
   end

   if splitmark_start ~= "" then splitmark_start = splitmark_start .. " " end
   if splitmark_end   ~= "" then splitmark_end   = " " .. splitmark_end   end

   local handle_rp = Me.handle_rp_syntax
   local rp_stack  = {}   -- tracks currently-open RP delimiters
   -- Bytes to skip at the start of each chunk_text before walking for delimiters.
   -- On the first chunk this is 0 (no splitmark prefix yet).
   -- After each cut it is set to #splitmark_start + total injected opener bytes,
   -- so that the re-opened delimiter prefix is not re-parsed into the stack.
   local sm_skip   = 0

   local chunks = {}
   while( text:len() + pad_len > chunk_size ) do
      for i = chunk_size - splitmark_end:len() - pad_len, 1, -1 do
         local ch = string.byte( text, i )
         if ch == 32 or ch == 1 then
            local offset = 0
            if ch == 32 then offset = 1 end

            local chunk_text = text:sub( 1, i-1 )
            local remainder  = text:sub( i+offset )

            if handle_rp then
               -- Walk only new content, skipping splitmark + injected opener prefix.
               UpdateDelimStack( chunk_text:sub( sm_skip + 1 ), rp_stack )

               local opener_bytes = 0
               if #rp_stack > 0 then
                  chunk_text = AppendClosers( chunk_text, rp_stack )
                  local reopened = PrependOpeners( "", rp_stack )
                  opener_bytes = #reopened
                  remainder = reopened .. remainder
               end
               sm_skip = #splitmark_start + opener_bytes
            end

            table.insert( chunks, chunk_prefix .. chunk_text .. splitmark_end
                                                            .. chunk_suffix )
            text = splitmark_start .. remainder
            break
         end
         if i <= 16 then
            for i = chunk_size - splitmark_end:len() - pad_len, 1, -1 do
               local ch = text:byte(i)
               if (ch >= 32 and ch < 128) or (ch >= 192) then
                  local chunk_text = text:sub( 1, i-1 )
                  local remainder  = text:sub( i )

                  if handle_rp then
                     UpdateDelimStack( chunk_text:sub( sm_skip + 1 ), rp_stack )

                     local opener_bytes = 0
                     if #rp_stack > 0 then
                        chunk_text = AppendClosers( chunk_text, rp_stack )
                        local reopened = PrependOpeners( "", rp_stack )
                        opener_bytes = #reopened
                        remainder = reopened .. remainder
                     end
                     sm_skip = #splitmark_start + opener_bytes
                  end

                  table.insert( chunks, chunk_prefix .. chunk_text
                                        .. splitmark_end .. chunk_suffix )
                  text = splitmark_start .. remainder
                  break
               end
               if i <= 128 then return {""} end
            end
            break
         end
      end
   end

   table.insert( chunks, chunk_prefix .. text .. chunk_suffix )

   local counters = {1,1,1, 1,1,1, 1,1,1}
   for i = 1, #chunks do
      chunks[i] = chunks[i]:gsub("\001\002(%d)\002*\003", function(index)
         index = index:byte(1) - 48
         local text = replaced_links[index][counters[index]]
         counters[index] = counters[index] + 1
         return text or ""
      end)
   end

   return chunks
end

-------------------------------------------------------------------------------
-- Queue a single message chunk for sending.
local function ChatQueueInsert( entry )
   local insert_index = #Me.chat_queue + 1
   for k, v in ipairs( Me.chat_queue ) do
      if v.prio > entry.prio then insert_index = k; break end
   end
   table.insert( Me.chat_queue, insert_index, entry )
end

function Me.QueueChat( msg, type, arg3, target )
   type = type:upper()

   -- During editbox pre-send interception, the first chunk is captured here
   -- and delivered by setting the editbox text instead of being queued.
   -- We set a gate flag so ChatQueueNext won't dispatch chunk[2] until
   -- the server echo for chunk[1] arrives.
   if Me.capturing_first_chunk and Me.editbox_first_chunk == nil then
      Me.editbox_first_chunk    = msg
      Me.capturing_first_chunk  = false
      return
   end

   -- Only gate the queue if the message actually split into 2+ chunks: the
   -- gate is armed when chunk[2] arrives from the same editbox send.
   -- Deciding from the actual chunks (rather than the raw editbox length)
   -- keeps text that shrinks before splitting, such as spellcheck highlight
   -- codes, from arming the gate for a single-chunk message.
   if Me.inside_hook == "CHAT" and Me.editbox_first_chunk ~= nil
                               and not Me.editbox_gate_armed then
      Me.editbox_gate_armed = true
      Me.ArmFirstChunkGate( type )
   end

   local msg_pack = {
      msg    = msg;
      type   = type;
      arg3   = arg3;
      target = target;
      id     = Me.message_id;
      prio   = 1;
   }
   Me.message_id = Me.message_id + 1

   local queue_index = QUEUED_TYPES[type]

   if queue_index then
      if msg == "" then return end
      if msg:find( "卍" ) or msg:find( "卐" ) then return end
      if UnitIsDeadOrGhost( "player" ) and (type == "SAY"
                                        or type == "EMOTE"
                                        or type == "YELL") then
         UIErrorsFrame:AddMessage( ERR_CHAT_WHILE_DEAD, 1.0, 0.1, 0.1, 1.0 )
         return
      end
      ChatQueueInsert( msg_pack )
      Me.ChatQueueNext()
   else
      -- Non-queued types (PARTY, RAID, WHISPER etc.) go straight to the
      -- throttler without waiting for a server confirmation echo.
      --
      -- Metadata rides along with these only. Queued types can't carry it:
      -- their delivery isn't guaranteed, so pairing a guaranteed addon message
      -- with a message that might be dropped and retried would desync them.
      if #Me.metadata > 0 then
         local meta   = {}
         local source = Me.metadata
         msg_pack.meta = meta

         local i = 1
         while i <= #source do
            meta[#meta+1] = source[i]      -- prefix or function
            meta[#meta+1] = source[i+1]    -- text or arg

            if not source[i+2] then
               -- Not perchunk: consume it so only this chunk carries it.
               table.remove( source, i )
               table.remove( source, i )
               table.remove( source, i )
            else
               i = i + 3
            end
         end
      end
      -- During editbox capture, chunk[1] hasn't been staged yet. Defer
      -- subsequent chunks so the throttler doesn't send them before chunk[1].
      if Me.capturing_first_chunk == false and Me.editbox_first_chunk ~= nil then
         Me.editbox_deferred_commits = Me.editbox_deferred_commits or {}
         table.insert( Me.editbox_deferred_commits, msg_pack )
      else
         Me.CommitChat( msg_pack )
      end
   end
end

-- Hold chunk[2+] until the server echo for chunk[1] arrives.
function Me.ArmFirstChunkGate( type )
   Me.waiting_for_first_chunk = true
   -- Only manage sending_active and the indicator for queued types.
   -- Non-queued types (PARTY/RAID/WHISPER/INSTANCE) use THROTTLER_START
   -- and THROTTLER_STOP for indicator visibility instead, matching the
   -- original EmoteSplitter design. The timeout timer is also only needed
   -- for queued types since non-queued have no echo-wait confirmation path.
   if QUEUED_TYPES[type] then
      if not Me.sending_active then
         Me.sending_active = true
         Me.FireEvent( "SEND_START" )
      end
      -- Safety timeout — if the echo never arrives, clear the gate
      -- so the queue doesn't stall forever.
      Me.Timer_Start( "enscriber_first_chunk_timeout", "push",
         Me.CHAT_TIMEOUT, function()
            if Me.waiting_for_first_chunk then
               Me.DebugLog( "First chunk echo timeout — releasing gate." )
               Me.ReleaseFirstChunkGate()
            end
         end)
   end
end

-- chunk[1]'s echo arrived (or timed out): let the queue dispatch chunk[2+].
function Me.ReleaseFirstChunkGate()
   Me.waiting_for_first_chunk = false
   Me.Timer_Cancel( "enscriber_first_chunk_timeout" )
   Me.ChatQueueNext()
end

function Me.AnyChannelsBusy()
   for i = 1, Me.NUM_CHANNELS do
      if Me.channels_busy[i] then return true end
   end
end

function Me.SendingActive()
   return Me.sending_active
end

-------------------------------------------------------------------------------
-- Queue dispatcher. Sends queued messages when their channel is free.
function Me.ChatQueueNext()
   -- Don't dispatch until the server echo for chunk[1] has arrived.
   if Me.waiting_for_first_chunk then return end

   if #Me.chat_queue == 0 then
      if not Me.AnyChannelsBusy() and Me.sending_active then
         Me.FireEvent( "SEND_DONE" )
         Me.sending_active = false
      end
      return
   end

   if not Me.sending_active then
      Me.sending_active = true
      Me.FireEvent( "SEND_START" )
   end

   local all_busy = true
   local i = 1
   while i <= #Me.chat_queue do
      local q = Me.chat_queue[i]
      local channel = QUEUED_TYPES[q.type]
      if not Me.channels_busy[channel] then
         Me.channels_busy[channel]  = q
         Me.inside_chat_queue       = true
         Me.CommitChat( q )
         Me.inside_chat_queue       = false
         -- Check if all channels are now occupied.
         all_busy = true
         for c = 1, Me.NUM_CHANNELS do
            if not Me.channels_busy[c] then all_busy = false; break end
         end
         if all_busy then break end
      end
      i = i + 1
   end

   if not Me.AnyChannelsBusy() and Me.sending_active then
      Me.FireEvent( "SEND_DONE" )
      Me.sending_active = false
   end
end

-------------------------------------------------------------------------------
function Me.OnChatSent( msg )
   local channel = QUEUED_TYPES[ msg.type ]
   if not channel then return end

   Me.Timer_Start( "enscriber_channel_"..channel, "push",
                          Me.CHAT_TIMEOUT, Me.ChatDeath, channel )

   -- If channels_busy was already cleared before we got here (e.g. an echo
   -- from a prior chunk confirmed this one prematurely), cancel immediately.
   if not Me.channels_busy[channel] then
      Me.Timer_Cancel( "enscriber_channel_"..channel )
      return
   end
end

function Me.ChatDeath( channel )
   Me.FireEvent( "SEND_DEATH", Me.chat_queue )
   if Me.debug_mode then
      Me.DebugLog( "Chat death! channel=", channel )
      print( "  Channels busy:", not not Me.channels_busy[1],
                                not not Me.channels_busy[2] )
      print( "  Copying chat queue to ENSCRIBER_DUMP_CHATQUEUE." )
      ENSCRIBER_DUMP_CHATQUEUE = {}
      for _, v in ipairs( Me.chat_queue ) do
         table.insert( ENSCRIBER_DUMP_CHATQUEUE, v )
      end
   end
   wipe( Me.chat_queue )
   Me.sending_active = false
   Me.waiting_for_first_chunk = false
   Me.Timer_Cancel( "enscriber_first_chunk_timeout" )
   for i = 1, Me.NUM_CHANNELS do
      Me.channels_busy[i] = nil
   end
end

function Me.ChatConfirmed( channel, skip_event )
   Me.StopLatencyRecording()
   Me.channel_failures[channel] = nil
   if not skip_event then
      Me.FireEvent( "SEND_CONFIRMED", Me.channels_busy[channel] )
   end
   Me.channels_busy[channel] = nil
   Me.Timer_Cancel( "enscriber_channel_"..channel )
   if not Me.inside_chat_queue then
      Me.ChatQueueNext()
   end
end

function Me.ChatFailed( channel )
   Me.channel_failures[channel] = (Me.channel_failures[channel] or 0) + 1
   if Me.channel_failures[channel] >= Me.FAILURE_LIMIT then
      Me.ChatDeath( channel )
      return
   end
   Me.FireEvent( "SEND_FAIL", Me.channels_busy[channel] )
   local wait_time
   if channel == 2 then
      wait_time = Me.CHAT_THROTTLE_WAIT
   else
      wait_time = math.min( 10, math.max( 1.5 + Me.GetLatency(),
                                          Me.CHAT_THROTTLE_WAIT ))
   end
   Me.Timer_Start( "enscriber_channel_"..channel, "push", wait_time,
                                                 Me.ChatFailedRetry, channel )
end

function Me.ChatFailedRetry( channel )
   Me.FireEvent( "SEND_RECOVER", Me.channels_busy[channel] )
   Me.channels_busy[channel] = nil
   Me.ChatQueueNext()
end

local function RemoveFromTable( target, value )
   for k, v in ipairs( target ) do
      if v == value then table.remove( target, k ); return end
   end
end
Me.RemoveFromTable = RemoveFromTable

-- Confirm a queued message by matching the chat echo's type and sender GUID.
-- Pure echo-wait model: no speculative timers. The 10-second death timer is
-- the only safety net if an echo never arrives.
function Me.TryConfirm( kind, guid )
   local channel = QUEUED_TYPES[kind]
   if not channel then return end

   -- If we're waiting for chunk[1]'s echo, this is it. Clear the gate
   -- and let the queue start dispatching chunk[2+].
   if Me.waiting_for_first_chunk then
      if guid == Me.PLAYER_GUID then
         Me.ReleaseFirstChunkGate()
      end
      return
   end

   if Me.channels_busy[channel] and kind == Me.channels_busy[channel].type
                                          and guid == Me.PLAYER_GUID then
      RemoveFromTable( Me.chat_queue, Me.channels_busy[channel] )
      Me.ChatConfirmed( channel )
   end
end

-------------------------------------------------------------------------------
-- Latency tracking
function Me.StartLatencyRecording()
   Me.latency_recording = GetTime()
end

function Me.StopLatencyRecording()
   if not Me.latency_recording then return end
   local time = GetTime() - Me.latency_recording
   if time <= 0.001 then Me.latency_recording = nil; return end
   time = math.min( time, 10 )
   if time > Me.latency then
      Me.latency = time
   else
      Me.latency = Me.latency * 0.80 + time * 0.20
   end
   Me.latency_recording = nil
end

function Me.GetLatency()
   local _, _, latency_home = GetNetStats()
   local latency = math.max( Me.latency, latency_home/1000 )
   return math.min( latency, 10.0 )
end

-------------------------------------------------------------------------------
-- Channel 2/3 confirmation handlers (GUILD/OFFICER/CLUB/CLUBEDIT/CLUBDELETE)
function Me.OnChatMsgSystem( event, message, sender )
   if not Me.channels_busy[1] then return end
   if message == ERR_CHAT_THROTTLED and sender == "" then
      Me.StopLatencyRecording()
      Me.ChatFailed( 1 )
   end
end

-- Resolve a BN_WHISPER entry's editbox tell target (a name or BattleTag) to a
-- Battle.net account ID. The result is stored on the entry so each chunk is
-- resolved at most once, whether by the offline handler or the throttler.
-- Returns nil when the account can't be resolved.
function Me.ResolveBnetID( entry )
   if entry.bnet_id == nil then
      local id = false
      if BNet_GetBNetIDAccount then
         local ok, result = pcall( BNet_GetBNetIDAccount, entry.target )
         if ok and result then id = result end
      end
      entry.bnet_id = id
   end
   return entry.bnet_id or nil
end

function Me.OnChatMsgBnOffline( event, ... )
   local c = Me.channels_busy[1]
   if not c then return end
   local senderID = select( 13, ... )
   -- msg.target holds the editbox tell target (a name string), so it must be
   -- resolved to an account ID before comparing against bnSenderID.
   local function TargetMatches( entry )
      if entry.type ~= "BN_WHISPER" then return false end
      local id = Me.ResolveBnetID( entry )
      return id ~= nil and id == senderID
   end
   if TargetMatches( c ) then
      local i = 1
      while Me.chat_queue[i] do
         local q = Me.chat_queue[i]
         if TargetMatches( q ) then
            table.remove( Me.chat_queue, i )
         else
            i = i + 1
         end
      end
      Me.ChatConfirmed( 1, true )
   end
end

function Me.OnChatMsgGuildOfficer( event, _,_,_,_,_,_,_,_,_,_,_, guid )
   -- If waiting for chunk[1]'s echo, this is it.
   if Me.waiting_for_first_chunk and guid == Me.PLAYER_GUID then
      Me.ReleaseFirstChunkGate()
      return
   end

   local cq = Me.channels_busy[2]
   if cq and guid == Me.PLAYER_GUID then
      event = event:sub( 10 )
      if (cq.type == event) or (cq.type == "CLUB" and cq.arg3 == GetGuildClub()) then
         RemoveFromTable( Me.chat_queue, cq )
         Me.ChatConfirmed( 2 )
      end
   end
end

function Me.OnChatMsgCommunitiesChannel( event, _,_,_,_,_,_,_,_,_,_,_,
                                         guid, bn_sender_id )
   -- If waiting for chunk[1]'s echo, this is it.
   if Me.waiting_for_first_chunk then
      if (guid and guid == Me.PLAYER_GUID)
         or (bn_sender_id and bn_sender_id ~= 0 and BNIsSelf(bn_sender_id)) then
         Me.ReleaseFirstChunkGate()
         return
      end
   end

   local cq = Me.channels_busy[2]
   if not cq then return end
   if (guid and guid == Me.PLAYER_GUID)
      or (bn_sender_id and bn_sender_id ~= 0 and BNIsSelf(bn_sender_id)) then
      RemoveFromTable( Me.chat_queue, cq )
      Me.ChatConfirmed( 2 )
   end
end

function Me.OnClubMessageAdded( event, club_id, stream_id, message_id )
   if not Me.waiting_for_first_chunk and not Me.channels_busy[2] then return end

   local message = C_Club.GetMessageInfo( club_id, stream_id, message_id )
   local is_self = message and message.author and message.author.isSelf
   if not is_self then return end

   -- If waiting for chunk[1]'s echo, this is it.
   if Me.waiting_for_first_chunk then
      Me.ReleaseFirstChunkGate()
      return
   end

   local cq = Me.channels_busy[2]
   if not cq then return end
   if cq.type == "CLUB" and cq.arg3 == club_id and cq.target == stream_id then
      RemoveFromTable( Me.chat_queue, cq )
      Me.ChatConfirmed( 2 )
   end
end

function Me.OnClubMessageUpdated( event, club, stream, message_id )
   local c = Me.channels_busy[3]
   if not c then return end
   if club == c.arg3 and stream == c.target then
      local info = C_Club.GetMessageInfo( club, stream, message_id )
      if info.author.isSelf then
         RemoveFromTable( Me.chat_queue, Me.channels_busy[3] )
         Me.ChatConfirmed( 3 )
      end
   end
end

function Me.OnClubError( event, action, error, club_type )
   Me.DebugLog( "Club error.", action, error, club_type )
   if Me.channels_busy[2]
           and action == Enum.ClubActionType.ErrorClubActionCreateMessage then
      Me.ChatFailed( 2 )
      return
   end
   local c = Me.channels_busy[3]
   if not c then return end
   if (c.type == "CLUBEDIT"
           and action == Enum.ClubActionType.ErrorClubActionEditMessage)
      or (c.type == "CLUBDELETE"
           and action == Enum.ClubActionType.ErrorClubActionDestroyMessage) then
      Me.ChatFailed( 3 )
   end
end

-------------------------------------------------------------------------------
-- Hooks
-- SendChatMessage is NOT replaced here. It is intercepted via the editbox
-- ChatFrame.OnEditBoxPreSendText callback, which runs inside the secure
-- hardware-event chain so it never taints C_ChatInfo.SendChatMessage.
-- BNSendWhisper is NOT replaced either. BN whispers arrive through the same
-- editbox callback as chat type "BN_WHISPER".
-- C_Club.SendMessage is still replaced because it doesn't share the same
-- taint restrictions.
Me.hooks = Me.hooks or {}

-- Returns true when a chat messaging lockdown is active (boss, M+, PvP).
-- Enscriber steps aside entirely during lockdown.
function Me.IsLocked()
   if InCombatLockdown() then return true end
   if C_ChatInfo and C_ChatInfo.InChatMessagingLockdown then
      if C_ChatInfo.InChatMessagingLockdown() then return true end
   end
   return false
end

-- Pre-send editbox callback. Intercepts before Blizzard calls SendText,
-- replaces editbox text with chunk[1], queues remaining chunks.
Me.editbox_hooked = Me.editbox_hooked or false
if not Me.editbox_hooked then
   Me.editbox_hooked = true
   EventRegistry:RegisterCallback(
      "ChatFrame.OnEditBoxPreSendText",
      function( _, editBox )
         if Me.IsLocked() then return end

         local msg = editBox:GetText()
         if not msg or msg == "" then return end

         local chat_type = ChatFrameUtil.GetActiveChatType()
         chat_type = chat_type and chat_type:upper() or "SAY"

         local language = editBox.languageID
         local target   = editBox:GetTellTarget() or editBox:GetChannelTarget()
         if target == 0 then target = nil end

         Me.editbox_first_chunk   = nil
         Me.capturing_first_chunk = true
         Me.editbox_gate_armed    = false
         -- Remembered so AddChat can detect a CHAT_NEW listener rerouting the
         -- message to a type the editbox can't deliver.
         Me.editbox_chat_type     = chat_type
         Me.editbox_cancel_send   = nil
         Me.inside_hook           = "CHAT"
         Me.AddChat( msg, chat_type, language, target )
         Me.inside_hook           = nil
         Me.capturing_first_chunk = false
         Me.editbox_gate_armed    = false
         Me.editbox_chat_type     = nil

         -- Set chunk[1] into the editbox. Blizzard's SendText will fire
         -- immediately after this hook returns, sending chunk[1] on the wire.
         -- Chunk[2+] are held by the waiting_for_first_chunk gate until the
         -- server echo for chunk[1] arrives.
         if Me.editbox_cancel_send then
            -- The message was rerouted or discarded downstream and is being
            -- delivered (or dropped) by us instead. Empty the editbox so
            -- Blizzard's SendText has nothing left to send.
            Me.editbox_cancel_send = nil
            Me.editbox_first_chunk = nil
            editBox:SetText( "" )
         elseif Me.editbox_first_chunk then
            editBox:SetText( Me.editbox_first_chunk )
            Me.editbox_first_chunk = nil
         end

         -- Flush deferred commits for non-queued types (PARTY/RAID/WHISPER)
         -- next frame, after Blizzard's SendText has sent chunk[1].
         local deferred = Me.editbox_deferred_commits
         Me.editbox_deferred_commits = nil

         if deferred then
            C_Timer.After( 0, function()
               for _, pack in ipairs( deferred ) do
                  Me.CommitChat( pack )
               end
            end)
         end
      end
   )
end

if not Me.hooks.ChatFrame_OpenChat then
   Me.hooks.ChatFrame_OpenChat = true
   hooksecurefunc(ChatFrameUtil, "OpenChat", function( ... )
      Me.OnOpenChat( ... )
   end)
end

if C_Club then
   if not Me.hooks.ClubSendMessage then
      Me.hooks.ClubSendMessage = C_Club.SendMessage
      C_Club.SendMessage = function( ... )
         return Me.ClubSendMessageHook( ... )
      end
   end
end

-------------------------------------------------------------------------------
-- Timer API
-------------------------------------------------------------------------------
Me.timers = {}
Me.last_triggered = {}

function Me.Timer_Start( slot, mode, period, func, ... )
   if mode == "cooldown" and not Me.timers[slot] then
      local time_to_next = (Me.last_triggered[slot] or (-period))
                           + period - GetTime()
      if time_to_next <= 0 then
         Me.last_triggered[slot] = GetTime()
         func()
         return
      end
      mode   = "ignore"
      period = time_to_next
   end
   if Me.timers[slot] then
      if mode == "push" then
         Me.timers[slot]:Cancel()
      elseif mode == "duplicate" then
         -- intentionally left empty
      else
         return
      end
   end
   local args = {...}
   -- Cancellable handle: a cancelled timer never runs its callback, instead
   -- of firing later and discarding itself.
   Me.timers[slot] = C_Timer.NewTimer( period, function()
      Me.timers[slot] = nil
      Me.last_triggered[slot] = GetTime()
      func( unpack( args ))
   end)
end

function Me.Timer_Cancel( slot )
   if Me.timers[slot] then
      Me.timers[slot]:Cancel()
      Me.timers[slot] = nil
   end
end

function Me.DebugLog( ... )
   if not Me.debug_mode then return end
   print( "[Enscriber-Debug]", ... )
end
