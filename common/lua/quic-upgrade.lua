-- Source: https://github.com/Flowseal/zapret-discord-youtube/blob/f6e722372173005b658ee9f9df0a1f05083428c8/lua/quic-upgrade.lua
--[[
MIT License

Copyright (c) 2016-2026 bol-van
Copyright (c) 2024-2026 Flowseal

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
]]

local quic_v1 = string.char(0, 0, 0, 1)
local quic_v2_long_header = string.char(0xd0, 0x6b, 0x33, 0x43, 0xcf)

function quic_upgrade(ctx, desync)
    if not desync.outgoing or not desync.dis.udp or not replay_first(desync) then
        return
    end

    local payload = desync.dis.payload
    if #payload < 7 or payload:sub(2, 5) ~= quic_v1 then
        return
    end

    local dcid_length = payload:byte(6)
    local scid_length = payload:byte(7 + dcid_length)
    if dcid_length < 8 or dcid_length > 20 or not scid_length or scid_length > 20 then
        return
    end

    local header_end = 7 + dcid_length + scid_length
    if #payload < header_end then
        return
    end

    local header = quic_v2_long_header .. payload:sub(6, header_end)
    rawsend_payload_segmented(desync, header .. string.rep("\0", 1200 - #header))
end
