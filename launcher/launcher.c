// Laptop TuneUp launcher: extracts the embedded PowerShell scripts and opens the window.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <shlobj.h>
#include <stdio.h>
#include <wchar.h>

static int write_resource(int id, const wchar_t *path) {
    HRSRC r = FindResourceW(NULL, MAKEINTRESOURCEW(id), (LPCWSTR)RT_RCDATA);
    if (!r) return 0;
    HGLOBAL g = LoadResource(NULL, r);
    DWORD size = SizeofResource(NULL, r);
    void *data = LockResource(g);
    if (!data) return 0;
    HANDLE f = CreateFileW(path, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (f == INVALID_HANDLE_VALUE) return 0;
    DWORD written = 0;
    BOOL ok = WriteFile(f, data, size, &written, NULL);
    CloseHandle(f);
    return ok && written == size;
}

int WINAPI wWinMain(HINSTANCE hInst, HINSTANCE hPrev, PWSTR cmdLine, int nShow) {
    wchar_t base[MAX_PATH], dir[MAX_PATH], gui[MAX_PATH], worker[MAX_PATH], ps[MAX_PATH], sysdir[MAX_PATH];
    if (FAILED(SHGetFolderPathW(NULL, CSIDL_COMMON_APPDATA, NULL, 0, base))) {
        MessageBoxW(NULL, L"Could not find the ProgramData folder.", L"Laptop TuneUp", MB_ICONERROR);
        return 1;
    }
    swprintf(dir, MAX_PATH, L"%ls\\LaptopTuneUp", base);
    CreateDirectoryW(dir, NULL);
    swprintf(dir, MAX_PATH, L"%ls\\LaptopTuneUp\\app", base);
    CreateDirectoryW(dir, NULL);
    swprintf(worker, MAX_PATH, L"%ls\\TuneUp.ps1", dir);
    swprintf(gui, MAX_PATH, L"%ls\\Gui.ps1", dir);
    if (!write_resource(101, worker) || !write_resource(102, gui)) {
        MessageBoxW(NULL, L"Could not unpack Laptop TuneUp. Is another copy already running?", L"Laptop TuneUp", MB_ICONERROR);
        return 1;
    }
    GetSystemDirectoryW(sysdir, MAX_PATH);
    swprintf(ps, MAX_PATH, L"%ls\\WindowsPowerShell\\v1.0\\powershell.exe", sysdir);

    wchar_t cmd[4096];
    swprintf(cmd, 4096, L"\"%ls\" -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File \"%ls\" %ls",
             ps, gui, (cmdLine && *cmdLine) ? cmdLine : L"");

    STARTUPINFOW si; PROCESS_INFORMATION pi;
    ZeroMemory(&si, sizeof(si)); si.cb = sizeof(si);
    si.dwFlags = STARTF_USESHOWWINDOW; si.wShowWindow = SW_HIDE;
    ZeroMemory(&pi, sizeof(pi));
    if (!CreateProcessW(NULL, cmd, NULL, NULL, FALSE, CREATE_NO_WINDOW, NULL, dir, &si, &pi)) {
        MessageBoxW(NULL, L"Could not start Windows PowerShell.", L"Laptop TuneUp", MB_ICONERROR);
        return 1;
    }
    WaitForSingleObject(pi.hProcess, INFINITE);
    DWORD code = 0;
    GetExitCodeProcess(pi.hProcess, &code);
    CloseHandle(pi.hProcess); CloseHandle(pi.hThread);
    return (int)code;
}
