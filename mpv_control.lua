-- Windows/macOS向けmpvプロセス起動・JSON IPC通信ヘルパー。
-- OBS同梱のLuaJIT FFIだけを使用し、外部ランタイムを必要としない。

local ffi = require("ffi")
local bit = require("bit")

local M = {}

local is_windows = ffi.os == "Windows"
local is_macos = ffi.os == "OSX"

function M.platform()
    if is_windows then return "windows" end
    if is_macos then return "macos" end
    return "unsupported"
end

function M.default_ipc_endpoint()
    if is_windows then return "\\\\.\\pipe\\mpvsocket" end
    if is_macos then return "/tmp/mpvsocket" end
    return ""
end

function M.normalize_ipc_endpoint(value)
    value = tostring(value or "")
    if value == "" then return M.default_ipc_endpoint() end
    if is_windows and value:sub(1, 9):lower() ~= "\\\\.\\pipe\\" then
        return "\\\\.\\pipe\\" .. value
    end
    return value
end

function M.executable_filter()
    if is_windows then return "mpv executable (mpv.exe);;Executable files (*.exe)" end
    return "mpv executable (*)"
end

function M.normalize_executable_path(value)
    value = tostring(value or "")
    if is_macos and value:match("%.app/?$") then
        return value:gsub("/$", "") .. "/Contents/MacOS/mpv"
    end
    return value
end

function M.paths_equal(expected, actual)
    expected = tostring(expected)
    actual = tostring(actual)
    if is_windows then
        expected = expected:gsub("/", "\\"):lower()
        actual = actual:gsub("/", "\\"):lower()
    end
    return expected == actual
end

function M.reap_processes()
    return false
end

local function windows_quote_arg(value)
    value = tostring(value)
    local out = {'"'}
    local backslashes = 0

    for i = 1, #value do
        local ch = value:sub(i, i)
        if ch == "\\" then
            backslashes = backslashes + 1
        elseif ch == '"' then
            out[#out + 1] = string.rep("\\", backslashes * 2 + 1)
            out[#out + 1] = '"'
            backslashes = 0
        else
            if backslashes > 0 then
                out[#out + 1] = string.rep("\\", backslashes)
                backslashes = 0
            end
            out[#out + 1] = ch
        end
    end

    if backslashes > 0 then
        out[#out + 1] = string.rep("\\", backslashes * 2)
    end
    out[#out + 1] = '"'
    return table.concat(out)
end

M.windows_quote_arg = windows_quote_arg

if is_macos then
    ffi.cdef([[
    struct ORWM_sockaddr_un {
        unsigned char sun_len;
        unsigned char sun_family;
        char sun_path[104];
    };

    struct ORWM_mach_timebase_info {
        uint32_t numer;
        uint32_t denom;
    };

    int access(const char *path, int mode);
    int renamex_np(const char *old_path, const char *new_path, unsigned int flags);
    char *strerror(int errnum);
    uint64_t mach_absolute_time(void);
    int mach_timebase_info(struct ORWM_mach_timebase_info *info);

    int posix_spawnattr_init(void **attr);
    int posix_spawnattr_setflags(void **attr, short flags);
    int posix_spawnattr_destroy(void **attr);
    int posix_spawn_file_actions_init(void **actions);
    int posix_spawn_file_actions_addinherit_np(void **actions, int fd);
    int posix_spawn_file_actions_destroy(void **actions);
    int posix_spawn(int *pid, const char *path, void *const *file_actions,
                    void *const *attrp, char *const *argv, char *const *envp);
    char ***_NSGetEnviron(void);
    int waitpid(int pid, int *status, int options);

    int socket(int domain, int type, int protocol);
    int connect(int socket, const void *address, unsigned int address_len);
    long send(int socket, const void *buffer, size_t length, int flags);
    long recv(int socket, void *buffer, size_t length, int flags);
    int setsockopt(int socket, int level, int option_name,
                   const void *option_value, unsigned int option_len);
    int fcntl(int fd, int cmd, ...);
    int close(int fd);
    ]])

    local C = ffi.C
    local AF_UNIX = 1
    local SOCK_STREAM = 1
    local SOL_SOCKET = 0xffff
    local SO_NOSIGPIPE = 0x1022
    local F_GETFD = 1
    local F_GETFL = 3
    local F_SETFL = 4
    local O_NONBLOCK = 0x00000004
    local EAGAIN = 35
    local WNOHANG = 1
    local RENAME_EXCL = 0x00000004
    local POSIX_SPAWN_CLOEXEC_DEFAULT = 0x4000
    local children = {}

    local timebase = ffi.new("struct ORWM_mach_timebase_info")
    if C.mach_timebase_info(timebase) ~= 0 or timebase.denom == 0 then
        timebase.numer = 1
        timebase.denom = 1
    end

    local function error_text(code)
        local message = C.strerror(code)
        return message ~= nil and ffi.string(message) or tostring(code)
    end

    local function configure_spawn()
        local attr = ffi.new("void *[1]")
        local result = C.posix_spawnattr_init(attr)
        if result ~= 0 then return nil, result end

        result = C.posix_spawnattr_setflags(attr, POSIX_SPAWN_CLOEXEC_DEFAULT)
        local actions = ffi.new("void *[1]")
        if result == 0 then
            result = C.posix_spawn_file_actions_init(actions)
        end

        if result == 0 then
            -- OBSの待ち受けソケットを引き継がず、開いている標準入出力だけを明示的に残す。
            for fd = 0, 2 do
                if C.fcntl(fd, F_GETFD) >= 0 then
                    result = C.posix_spawn_file_actions_addinherit_np(actions, fd)
                    if result ~= 0 then break end
                end
            end
            if result == 0 then return attr, actions end
            C.posix_spawn_file_actions_destroy(actions)
        end

        C.posix_spawnattr_destroy(attr)
        return nil, result
    end

    function M.is_supported()
        return true
    end

    function M.file_exists(path)
        return C.access(tostring(path), 0) == 0
    end

    function M.move_file(source, destination)
        if C.renamex_np(tostring(source), tostring(destination), RENAME_EXCL) ~= 0 then
            local code = ffi.errno()
            return false, string.format("%s (errno=%d)", error_text(code), code)
        end
        return true
    end

    -- macOSのNSScreen.screens順とCoreGraphicsの列挙順は同一保証がないため、
    -- 独自の事前検証は行わずmpvの--fs-screenへ番号をそのまま渡す。
    function M.monitor_count()
        return nil
    end

    function M.now_ms()
        return tonumber(C.mach_absolute_time())
            * tonumber(timebase.numer)
            / tonumber(timebase.denom)
            / 1000000
    end

    function M.launch(executable, arguments)
        local attr, actions = configure_spawn()
        if not attr then
            return false, string.format("posix_spawn の設定に失敗: %s (errno=%d)", error_text(actions), actions)
        end

        local values = { tostring(executable) }
        for _, argument in ipairs(arguments) do
            values[#values + 1] = tostring(argument)
        end

        local storage = {}
        local argv = ffi.new("char *[?]", #values + 1)
        for i, value in ipairs(values) do
            local buffer = ffi.new("char[?]", #value + 1)
            ffi.copy(buffer, value, #value)
            storage[i] = buffer
            argv[i - 1] = buffer
        end
        argv[#values] = nil

        local pid = ffi.new("int[1]")
        local environ = C._NSGetEnviron()[0]
        local result = C.posix_spawn(pid, values[1], actions, attr, argv, environ)
        C.posix_spawn_file_actions_destroy(actions)
        C.posix_spawnattr_destroy(attr)
        if result ~= 0 then
            return false, string.format("%s (errno=%d)", error_text(result), result)
        end

        local process_id = tonumber(pid[0])
        children[process_id] = true
        return true, process_id
    end

    function M.reap_processes()
        local status = ffi.new("int[1]")
        for pid in pairs(children) do
            local result = C.waitpid(pid, status, WNOHANG)
            if result == pid or result < 0 then
                children[pid] = nil
            end
        end
        return next(children) ~= nil
    end

    local SocketClient = {}
    SocketClient.__index = SocketClient

    function SocketClient:write_line(line)
        if not self.fd then return false, "socket closed" end
        local data = tostring(line) .. "\n"
        local offset = 0
        while offset < #data do
            local ptr = ffi.cast("const unsigned char *", data) + offset
            local written = C.send(self.fd, ptr, #data - offset, 0)
            if written < 0 then
                local code = ffi.errno()
                return false, string.format("%s (errno=%d)", error_text(code), code)
            end
            if written == 0 then return false, "zero-byte write" end
            offset = offset + tonumber(written)
        end
        return true
    end

    function SocketClient:read_available()
        if not self.fd then return nil, "socket closed" end
        local buffer = ffi.new("unsigned char[65536]")
        local bytes_read = C.recv(self.fd, buffer, 65536, 0)
        if bytes_read > 0 then
            return ffi.string(buffer, tonumber(bytes_read))
        elseif bytes_read == 0 then
            return nil, "socket closed"
        end

        local code = ffi.errno()
        if code == EAGAIN then return "" end
        return nil, string.format("%s (errno=%d)", error_text(code), code)
    end

    function SocketClient:close()
        if self.fd then
            C.close(self.fd)
            self.fd = nil
        end
    end

    function M.connect(socket_path)
        socket_path = tostring(socket_path)
        if #socket_path >= 104 then
            return nil, "Unix socket path is too long"
        end

        local fd = C.socket(AF_UNIX, SOCK_STREAM, 0)
        if fd < 0 then
            local code = ffi.errno()
            return nil, string.format("%s (errno=%d)", error_text(code), code)
        end

        local one = ffi.new("int[1]", 1)
        if C.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, one, ffi.sizeof(one)) ~= 0 then
            local code = ffi.errno()
            C.close(fd)
            return nil, string.format("%s (errno=%d)", error_text(code), code)
        end

        local address = ffi.new("struct ORWM_sockaddr_un")
        address.sun_len = 2 + #socket_path
        address.sun_family = AF_UNIX
        ffi.copy(address.sun_path, socket_path, #socket_path)

        if C.connect(fd, address, address.sun_len) ~= 0 then
            local code = ffi.errno()
            C.close(fd)
            return nil, string.format("%s (errno=%d)", error_text(code), code)
        end

        local flags = C.fcntl(fd, F_GETFL, 0)
        -- LuaJIT FFIでは可変長引数に渡すLua数値はdoubleになる。
        local nonblocking_flags = ffi.cast("int", bit.bor(flags, O_NONBLOCK))
        if flags < 0 or C.fcntl(fd, F_SETFL, nonblocking_flags) ~= 0 then
            local code = ffi.errno()
            C.close(fd)
            return nil, string.format("%s (errno=%d)", error_text(code), code)
        end

        return setmetatable({ fd = fd }, SocketClient)
    end

    return M
end

if not is_windows then
    function M.is_supported() return false end
    function M.file_exists() return false end
    function M.move_file() return false, "Windowsでのみ利用できます" end
    function M.monitor_count() return 0 end
    function M.now_ms() return math.floor(os.clock() * 1000) end
    function M.launch() return false, "Windowsでのみ利用できます" end
    function M.connect() return nil, "Windowsでのみ利用できます" end
    return M
end

ffi.cdef([[
typedef struct {
    unsigned long cb;
    uint16_t *lpReserved;
    uint16_t *lpDesktop;
    uint16_t *lpTitle;
    unsigned long dwX;
    unsigned long dwY;
    unsigned long dwXSize;
    unsigned long dwYSize;
    unsigned long dwXCountChars;
    unsigned long dwYCountChars;
    unsigned long dwFillAttribute;
    unsigned long dwFlags;
    unsigned short wShowWindow;
    unsigned short cbReserved2;
    unsigned char *lpReserved2;
    void *hStdInput;
    void *hStdOutput;
    void *hStdError;
} ORWM_STARTUPINFOW;

typedef struct {
    void *hProcess;
    void *hThread;
    unsigned long dwProcessId;
    unsigned long dwThreadId;
} ORWM_PROCESS_INFORMATION;

int MultiByteToWideChar(unsigned int CodePage, unsigned long dwFlags,
                        const char *lpMultiByteStr, int cbMultiByte,
                        uint16_t *lpWideCharStr, int cchWideChar);
void *CreateFileW(const uint16_t *lpFileName, unsigned long dwDesiredAccess,
                  unsigned long dwShareMode, void *lpSecurityAttributes,
                  unsigned long dwCreationDisposition,
                  unsigned long dwFlagsAndAttributes, void *hTemplateFile);
int WriteFile(void *hFile, const void *lpBuffer, unsigned long nNumberOfBytesToWrite,
              unsigned long *lpNumberOfBytesWritten, void *lpOverlapped);
int ReadFile(void *hFile, void *lpBuffer, unsigned long nNumberOfBytesToRead,
             unsigned long *lpNumberOfBytesRead, void *lpOverlapped);
int PeekNamedPipe(void *hNamedPipe, void *lpBuffer, unsigned long nBufferSize,
                  unsigned long *lpBytesRead, unsigned long *lpTotalBytesAvail,
                  unsigned long *lpBytesLeftThisMessage);
int CloseHandle(void *hObject);
unsigned long GetLastError(void);
unsigned long GetFileAttributesW(const uint16_t *lpFileName);
int MoveFileW(const uint16_t *lpExistingFileName, const uint16_t *lpNewFileName);
int GetSystemMetrics(int nIndex);
uint64_t GetTickCount64(void);
int CreateProcessW(const uint16_t *lpApplicationName, uint16_t *lpCommandLine,
                   void *lpProcessAttributes, void *lpThreadAttributes,
                   int bInheritHandles, unsigned long dwCreationFlags,
                   void *lpEnvironment, const uint16_t *lpCurrentDirectory,
                   ORWM_STARTUPINFOW *lpStartupInfo,
                   ORWM_PROCESS_INFORMATION *lpProcessInformation);
]])

local kernel32 = ffi.load("kernel32")
local user32 = ffi.load("user32")

local CP_UTF8 = 65001
local GENERIC_READ = 0x80000000
local GENERIC_WRITE = 0x40000000
local OPEN_EXISTING = 3
local INVALID_FILE_ATTRIBUTES = 0xffffffff
local FILE_ATTRIBUTE_DIRECTORY = 0x10
local CREATE_NO_WINDOW = 0x08000000
local CREATE_UNICODE_ENVIRONMENT = 0x00000400
local SM_CMONITORS = 80
local invalid_handle = ffi.cast("void *", -1)

local function to_wide(value)
    value = tostring(value)
    local length = kernel32.MultiByteToWideChar(CP_UTF8, 0, value, #value, nil, 0)
    if length <= 0 then
        return nil, tonumber(kernel32.GetLastError())
    end

    local buffer = ffi.new("uint16_t[?]", length + 1)
    local converted = kernel32.MultiByteToWideChar(CP_UTF8, 0, value, #value, buffer, length)
    if converted ~= length then
        return nil, tonumber(kernel32.GetLastError())
    end
    buffer[length] = 0
    return buffer
end

function M.is_supported()
    return true
end

function M.file_exists(path)
    local wide_path = to_wide(path)
    if not wide_path then return false end
    local attributes = tonumber(kernel32.GetFileAttributesW(wide_path))
    return attributes ~= INVALID_FILE_ATTRIBUTES
       and bit.band(attributes, FILE_ATTRIBUTE_DIRECTORY) == 0
end

function M.move_file(source, destination)
    local wide_source, source_error = to_wide(source)
    if not wide_source then return false, source_error end
    local wide_destination, destination_error = to_wide(destination)
    if not wide_destination then return false, destination_error end

    if kernel32.MoveFileW(wide_source, wide_destination) == 0 then
        return false, tonumber(kernel32.GetLastError())
    end
    return true
end

function M.monitor_count()
    return tonumber(user32.GetSystemMetrics(SM_CMONITORS))
end

function M.now_ms()
    return tonumber(kernel32.GetTickCount64())
end

function M.launch(executable, arguments)
    local command = { windows_quote_arg(executable) }
    for _, argument in ipairs(arguments) do
        command[#command + 1] = windows_quote_arg(argument)
    end

    local wide_executable, executable_error = to_wide(executable)
    if not wide_executable then return false, executable_error end
    local wide_command, command_error = to_wide(table.concat(command, " "))
    if not wide_command then return false, command_error end

    local startup_info = ffi.new("ORWM_STARTUPINFOW")
    startup_info.cb = ffi.sizeof(startup_info)
    local process_info = ffi.new("ORWM_PROCESS_INFORMATION")
    local flags = bit.bor(CREATE_NO_WINDOW, CREATE_UNICODE_ENVIRONMENT)

    local ok = kernel32.CreateProcessW(
        wide_executable,
        wide_command,
        nil,
        nil,
        0,
        flags,
        nil,
        nil,
        startup_info,
        process_info
    )
    if ok == 0 then
        return false, tonumber(kernel32.GetLastError())
    end

    kernel32.CloseHandle(process_info.hThread)
    kernel32.CloseHandle(process_info.hProcess)
    return true, tonumber(process_info.dwProcessId)
end

local PipeClient = {}
PipeClient.__index = PipeClient

function PipeClient:write_line(line)
    if not self.handle then return false, "pipe closed" end
    local data = tostring(line) .. "\n"
    local offset = 0

    while offset < #data do
        local written = ffi.new("unsigned long[1]")
        local ptr = ffi.cast("const unsigned char *", data) + offset
        if kernel32.WriteFile(self.handle, ptr, #data - offset, written, nil) == 0 then
            return false, tonumber(kernel32.GetLastError())
        end
        local count = tonumber(written[0])
        if count <= 0 then return false, "zero-byte write" end
        offset = offset + count
    end
    return true
end

function PipeClient:read_available()
    if not self.handle then return nil, "pipe closed" end
    local available = ffi.new("unsigned long[1]")
    if kernel32.PeekNamedPipe(self.handle, nil, 0, nil, available, nil) == 0 then
        return nil, tonumber(kernel32.GetLastError())
    end

    local count = math.min(tonumber(available[0]), 65536)
    if count == 0 then return "" end

    local buffer = ffi.new("unsigned char[?]", count)
    local bytes_read = ffi.new("unsigned long[1]")
    if kernel32.ReadFile(self.handle, buffer, count, bytes_read, nil) == 0 then
        return nil, tonumber(kernel32.GetLastError())
    end
    return ffi.string(buffer, tonumber(bytes_read[0]))
end

function PipeClient:close()
    if self.handle then
        kernel32.CloseHandle(self.handle)
        self.handle = nil
    end
end

function M.connect(pipe_name)
    local wide_name, conversion_error = to_wide(pipe_name)
    if not wide_name then return nil, conversion_error end
    local access = bit.bor(GENERIC_READ, GENERIC_WRITE)
    local handle = kernel32.CreateFileW(wide_name, access, 0, nil, OPEN_EXISTING, 0, nil)
    if handle == invalid_handle then
        return nil, tonumber(kernel32.GetLastError())
    end
    return setmetatable({ handle = handle }, PipeClient)
end

return M
