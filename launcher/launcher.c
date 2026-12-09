// Laptop TuneUp launcher: extracts the embedded PowerShell scripts and opens the window.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <shlobj.h>
#include <stdio.h>
#include <wchar.h>

// Unattended runs (CI / auto start) must never block on a message box.
static int g_quiet = 0;
static void fail_box(const wchar_t *msg) {
    if (!g_quiet) MessageBoxW(NULL, msg, L"Laptop TuneUp", MB_ICONERROR);
}

static int write_resource(int id, const wchar_t *path) {
    HRSRC r = FindResourceW(NULL, MAKEINTRESOURCEW(id), (LPCWSTR)RT_RCDATA);
    if (!r) return 0;
    HGLOBAL g = LoadResource(NULL, r);
    DWORD size = SizeofResource(NULL, r);
    void *data = LockResource(g);
    if (!g || !data) return 0;
    HANDLE f = CreateFileW(path, GENERIC_WRITE, FILE_SHARE_READ, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (f == INVALID_HANDLE_VALUE) return 0;
    DWORD written = 0;
    BOOL ok = WriteFile(f, data, size, &written, NULL);
    CloseHandle(f);
    return ok && written == size;
}

int WINAPI wWinMain(HINSTANCE hInst, HINSTANCE hPrev, PWSTR cmdLine, int nShow) {
    g_quiet = (cmdLine && (wcsstr(cmdLine, L"-CI") || wcsstr(cmdLine, L"-AutoStart")));
    wchar_t base[MAX_PATH] = {0}, dir[MAX_PATH] = {0}, gui[MAX_PATH] = {0}, worker[MAX_PATH] = {0}, ps[MAX_PATH] = {0}, sysdir[MAX_PATH] = {0};
    if (FAILED(SHGetFolderPathW(NULL, CSIDL_COMMON_APPDATA, NULL, 0, base))) {
        fail_box(L"Could not find the ProgramData folder.");
        return 1;
    }
    _snwprintf(dir, MAX_PATH - 1, L"%ls\\LaptopTuneUp", base);
    CreateDirectoryW(dir, NULL);
    _snwprintf(dir, MAX_PATH - 1, L"%ls\\LaptopTuneUp\\app", base);
    CreateDirectoryW(dir, NULL);
    _snwprintf(worker, MAX_PATH - 1, L"%ls\\TuneUp.ps1", dir);
    _snwprintf(gui, MAX_PATH - 1, L"%ls\\Gui.ps1", dir);
    if (!write_resource(101, worker) || !write_resource(102, gui)) {
        fail_box(L"Could not unpack Laptop TuneUp. Is another copy already running?");
        return 1;
    }
    GetSystemDirectoryW(sysdir, MAX_PATH);
    _snwprintf(ps, MAX_PATH - 1, L"%ls\\WindowsPowerShell\\v1.0\\powershell.exe", sysdir);

    wchar_t cmd[4096] = {0};
    _snwprintf(cmd, 4095, L"\"%ls\" -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File \"%ls\" %ls",
             ps, gui, (cmdLine && *cmdLine) ? cmdLine : L"");

    STARTUPINFOW si; PROCESS_INFORMATION pi;
    ZeroMemory(&si, sizeof(si)); si.cb = sizeof(si);
    // No STARTF_USESHOWWINDOW/SW_HIDE: it could hide the WinForms window itself. CREATE_NO_WINDOW hides the console.
    ZeroMemory(&pi, sizeof(pi));
    if (!CreateProcessW(NULL, cmd, NULL, NULL, FALSE, CREATE_NO_WINDOW, NULL, dir, &si, &pi)) {
        fail_box(L"Could not start Windows PowerShell.");
        return 1;
    }
    WaitForSingleObject(pi.hProcess, INFINITE);
    DWORD code = 1;
    if (!GetExitCodeProcess(pi.hProcess, &code)) code = 1;
    CloseHandle(pi.hProcess); CloseHandle(pi.hThread);
    return (int)code;
}
