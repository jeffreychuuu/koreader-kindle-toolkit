--[[--
Debug log for the translate plugin.

Writes one line to koreader/translate-debug.log (and to the KOReader log) so a
problem can be read back over USB instead of guessed at.
]]--

local okStorage, DataStorage = pcall(require, "datastorage")
local data_dir = okStorage and DataStorage:getDataDir() or "."

local okLogger, logger = pcall(require, "logger")

local Dbg = {}
local LOG = data_dir .. "/translate-debug.log"

function Dbg.write(fmt, ...)
    local msg = select("#", ...) > 0 and string.format(fmt, ...) or fmt
    if okLogger and logger then logger.info("translate: " .. msg) end
    local f = io.open(LOG, "a")
    if not f then return end
    f:write(os.date("%m-%d %H:%M:%S "), msg, "\n")
    f:close()
end

return Dbg
