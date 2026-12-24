/* Independent Windows-native custody acceptance; not the production Web launcher.
 * All children are this executable, created with exact handles, no shell.
 * Only our unnamed job or a process returned by our own CreateProcess is killed.
 */
#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0A00
#endif
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <wchar.h>

#ifndef PROC_THREAD_ATTRIBUTE_JOB_LIST
#define PROC_THREAD_ATTRIBUTE_JOB_LIST ProcThreadAttributeValue(13, FALSE, TRUE, FALSE)
#endif
#define WAIT_MS 15000u
#define CHILD_LIMIT_MS 60000u
#define DEADLINE_CODE 0xB00u
#define CHECK(x) do { if (!(x)) { fprintf(stderr, "%s:%d: %s (win32=%lu)\n", __FILE__, __LINE__, #x, (unsigned long)GetLastError()); ExitProcess(1); } } while (0)

typedef struct { HANDLE process; DWORD pid; } Process;
typedef struct { HANDLE process; DWORD pid; } Receipt;
typedef struct { HANDLE mapping, ready, stop, owner_exit, worker_ready, worker_done; Receipt *receipt; wchar_t base[100]; } Channel;
static wchar_t self[32768];
/* Explicit ownership accounting, independent of process-wide OS handle count.
 * Kernel/runtime one-time lazy handles are not in this list. Every handle we
 * acquire is registered and removed on exactly one successful CloseHandle. */
static HANDLE owned[64]; static unsigned owned_count;
static void own_handle(HANDLE h) { CHECK(h && h != INVALID_HANDLE_VALUE); for (unsigned i=0; i<owned_count; ++i) CHECK(owned[i] != h); CHECK(owned_count < 64); owned[owned_count++] = h; }
static void close_handle(HANDLE h) { unsigned i=0; while (i<owned_count && owned[i] != h) ++i; CHECK(i<owned_count); CHECK(CloseHandle(h)); owned[i]=owned[--owned_count]; }
static DWORD handle_snapshot(const char *stage) { DWORD n; CHECK(GetProcessHandleCount(GetCurrentProcess(), &n)); printf("HANDLES %s process=%lu explicit=%u\n", stage, (unsigned long)n, owned_count); fflush(stdout); return n; }
static void wait_exit(Process p) { CHECK(WaitForSingleObject(p.process, WAIT_MS) == WAIT_OBJECT_0); }
static DWORD exit_code(Process p) { DWORD code; CHECK(GetExitCodeProcess(p.process, &code)); return code; }
static void alive(Process p) { CHECK(WaitForSingleObject(p.process, 0) == WAIT_TIMEOUT); }
static void name(wchar_t *out, size_t n, const wchar_t *base, const wchar_t *suffix) {
    CHECK(swprintf(out, n, L"%ls-%ls", base, suffix) > 0);
}
static Channel channel_open(const wchar_t *base, BOOL create) {
    Channel c = {0}; wchar_t n[128];
    CHECK(wcslen(base) < sizeof(c.base)/sizeof(c.base[0])); wcscpy(c.base, base);
    name(n, 128, base, L"map");
    if (create) { c.mapping = CreateFileMappingW(INVALID_HANDLE_VALUE, NULL, PAGE_READWRITE, 0, sizeof(Receipt), n); CHECK(c.mapping && GetLastError() != ERROR_ALREADY_EXISTS); }
    else { c.mapping = OpenFileMappingW(FILE_MAP_ALL_ACCESS, FALSE, n); CHECK(c.mapping); }
    own_handle(c.mapping);
    c.receipt = MapViewOfFile(c.mapping, FILE_MAP_ALL_ACCESS, 0, 0, sizeof(Receipt)); CHECK(c.receipt);
    name(n, 128, base, L"ready");
    if (create) { c.ready = CreateEventW(NULL, TRUE, FALSE, n); CHECK(c.ready && GetLastError() != ERROR_ALREADY_EXISTS); }
    else { c.ready = OpenEventW(EVENT_MODIFY_STATE | SYNCHRONIZE, FALSE, n); CHECK(c.ready); }
    own_handle(c.ready);
    name(n, 128, base, L"stop");
    if (create) { c.stop = CreateEventW(NULL, TRUE, FALSE, n); CHECK(c.stop && GetLastError() != ERROR_ALREADY_EXISTS); }
    else { c.stop = OpenEventW(EVENT_MODIFY_STATE | SYNCHRONIZE, FALSE, n); CHECK(c.stop); }
    own_handle(c.stop);
    name(n, 128, base, L"owner-exit");
    if (create) { c.owner_exit = CreateEventW(NULL, TRUE, FALSE, n); CHECK(c.owner_exit && GetLastError() != ERROR_ALREADY_EXISTS); }
    else { c.owner_exit = OpenEventW(EVENT_MODIFY_STATE | SYNCHRONIZE, FALSE, n); CHECK(c.owner_exit); }
    own_handle(c.owner_exit);
    name(n, 128, base, L"worker-ready");
    if (create) { c.worker_ready = CreateEventW(NULL, TRUE, FALSE, n); CHECK(c.worker_ready && GetLastError() != ERROR_ALREADY_EXISTS); }
    else { c.worker_ready = OpenEventW(EVENT_MODIFY_STATE | SYNCHRONIZE, FALSE, n); CHECK(c.worker_ready); }
    own_handle(c.worker_ready);
    name(n, 128, base, L"worker-done");
    if (create) { c.worker_done = CreateEventW(NULL, TRUE, FALSE, n); CHECK(c.worker_done && GetLastError() != ERROR_ALREADY_EXISTS); }
    else { c.worker_done = OpenEventW(EVENT_MODIFY_STATE | SYNCHRONIZE, FALSE, n); CHECK(c.worker_done); }
    own_handle(c.worker_done);
    return c;
}
static Channel new_channel(unsigned i) { wchar_t base[100]; CHECK(swprintf(base, 100, L"Local\\BuguJobProbe-%lu-%llu-%u", (unsigned long)GetCurrentProcessId(), (unsigned long long)GetTickCount64(), i) > 0); return channel_open(base, TRUE); }
static void channel_close(Channel c) { CHECK(UnmapViewOfFile(c.receipt)); close_handle(c.mapping); close_handle(c.ready); close_handle(c.stop); close_handle(c.owner_exit); close_handle(c.worker_ready); close_handle(c.worker_done); }
static HANDLE new_job(void) {
    HANDLE job = CreateJobObjectW(NULL, NULL); CHECK(job); own_handle(job);
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION lim = {0};
    lim.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    CHECK(SetInformationJobObject(job, JobObjectExtendedLimitInformation, &lim, sizeof(lim)));
    DWORD flags; CHECK(GetHandleInformation(job, &flags)); CHECK(!(flags & HANDLE_FLAG_INHERIT));
    return job;
}
static void member(Process p, HANDLE job, BOOL expected) { BOOL yes; CHECK(IsProcessInJob(p.process, job, &yes)); CHECK(yes == expected); }
/* JOB_LIST assigns in CreateProcess, avoiding the user-mode CreateProcess/Assign gap.
 * Still suspended until membership is checked. Never enable handle inheritance.
 * This proves only observed post-admission lifecycle, not arbitrary interrupted
 * CreateProcess kernel internals. Assignment failure must not resume any child.
 */
static Process launch(HANDLE job, const wchar_t *role, const wchar_t *base, DWORD supervisor) {
    wchar_t command[32768]; CHECK(swprintf(command, 32768, L"\"%ls\" %ls %ls %lu", self, role, base, (unsigned long)supervisor) > 0);
    STARTUPINFOEXW startup = {0}; PROCESS_INFORMATION pi = {0};
    startup.StartupInfo.cb = job ? sizeof(startup) : sizeof(STARTUPINFOW);
    SIZE_T size = 0;
    if (job) {
        CHECK(!InitializeProcThreadAttributeList(NULL, 1, 0, &size) && GetLastError() == ERROR_INSUFFICIENT_BUFFER && size);
        startup.lpAttributeList = HeapAlloc(GetProcessHeap(), 0, size); CHECK(startup.lpAttributeList);
        CHECK(InitializeProcThreadAttributeList(startup.lpAttributeList, 1, 0, &size));
        CHECK(UpdateProcThreadAttribute(startup.lpAttributeList, 0, PROC_THREAD_ATTRIBUTE_JOB_LIST, &job, sizeof(job), NULL, NULL));
    }
    BOOL ok = CreateProcessW(self, command, NULL, NULL, FALSE, CREATE_SUSPENDED | (job ? EXTENDED_STARTUPINFO_PRESENT : 0), NULL, NULL, &startup.StartupInfo, &pi);
    DWORD create_error = GetLastError();
    if (job) { DeleteProcThreadAttributeList(startup.lpAttributeList); CHECK(HeapFree(GetProcessHeap(), 0, startup.lpAttributeList)); }
    SetLastError(create_error); CHECK(ok); own_handle(pi.hProcess); own_handle(pi.hThread);
    Process p = {pi.hProcess, pi.dwProcessId};
    if (job) {
        BOOL yes = FALSE;
        if (!IsProcessInJob(p.process, job, &yes) || !yes) { TerminateProcess(p.process, 1); wait_exit(p); close_handle(pi.hThread); close_handle(p.process); CHECK(FALSE); }
    }
    if (ResumeThread(pi.hThread) != 1) { TerminateProcess(p.process, 1); wait_exit(p); close_handle(pi.hThread); close_handle(p.process); CHECK(FALSE); }
    close_handle(pi.hThread); return p;
}
static void empty_job(HANDLE job) {
    ULONGLONG end = GetTickCount64() + WAIT_MS;
    for (;;) {
        JOBOBJECT_BASIC_ACCOUNTING_INFORMATION a = {0};
        CHECK(QueryInformationJobObject(job, JobObjectBasicAccountingInformation, &a, sizeof(a), NULL));
        if (a.ActiveProcesses == 0) return;
        CHECK(GetTickCount64() < end); Sleep(10);
    }
}
static void ready(Channel c, Process child) { CHECK(WaitForSingleObject(c.worker_ready, WAIT_MS) == WAIT_OBJECT_0); alive(child); }
static void publish(Channel c, Process child, DWORD supervisor) {
    ready(c, child);
    HANDLE parent = OpenProcess(PROCESS_DUP_HANDLE, FALSE, supervisor); CHECK(parent); own_handle(parent);
    HANDLE remote = NULL;
    CHECK(DuplicateHandle(GetCurrentProcess(), child.process, parent, &remote, SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, 0));
    close_handle(parent); c.receipt->pid = child.pid; c.receipt->process = remote; CHECK(SetEvent(c.ready));
}
static Process received(Channel c) {
    CHECK(WaitForSingleObject(c.ready, WAIT_MS) == WAIT_OBJECT_0);
    Process p = {c.receipt->process, c.receipt->pid}; CHECK(p.process && p.pid && GetProcessId(p.process) == p.pid); own_handle(p.process); alive(p); return p;
}
/* Windows does not specify a nonzero exit code for kill-on-last-job-close.
 * Prove actual termination of a ready, living child before its 60s bound,
 * with its cooperative stop and completion witnesses both unsignaled.
 * Do not mistake exit code 0 for worker success in these cases. */
static void interrupted(Channel c, Process p) {
    wait_exit(p);
    CHECK(WaitForSingleObject(c.stop, 0) == WAIT_TIMEOUT);
    CHECK(WaitForSingleObject(c.worker_done, 0) == WAIT_TIMEOUT);
    CHECK(exit_code(p) != STILL_ACTIVE);
}
static void completed(Channel c, Process p) {
    wait_exit(p); CHECK(exit_code(p) == 0);
    CHECK(WaitForSingleObject(c.stop, 0) == WAIT_OBJECT_0);
    CHECK(WaitForSingleObject(c.worker_done, 0) == WAIT_OBJECT_0);
}
static void report(const char *scenario, Process a, DWORD code) { printf("PASS %s pid=%lu exit=%lu\n", scenario, (unsigned long)a.pid, (unsigned long)code); fflush(stdout); }

static int worker(const wchar_t *role, const wchar_t *base, DWORD supervisor) {
    Channel c = channel_open(base, FALSE);
    if (!wcscmp(role, L"wait")) {
        CHECK(SetEvent(c.worker_ready));
        if (WaitForSingleObject(c.stop, CHILD_LIMIT_MS) != WAIT_OBJECT_0) return 91;
        CHECK(SetEvent(c.worker_done)); channel_close(c); return 0;
    }
    if (!wcscmp(role, L"tree")) {
        /* The descendant inherits this worker's job membership automatically. */
        Process grandchild = launch(NULL, L"wait", base, 0);
        publish(c, grandchild, supervisor); close_handle(grandchild.process); channel_close(c); return 17;
    }
    if (!wcscmp(role, L"owner")) {
        HANDLE job = new_job(); Process child = launch(job, L"wait", base, 0);
        publish(c, child, supervisor);
        /* Normal owner exit deliberately leaves its job handle open so the OS
         * closes it. Abrupt owner exit is forced only after this handshake. */
        if (WaitForSingleObject(c.owner_exit, CHILD_LIMIT_MS) != WAIT_OBJECT_0) return 92;
        close_handle(child.process); channel_close(c); (void)job; return 23;
    }
    return 93;
}
static DWORD run_round(unsigned offset, BOOL measured) {
    DWORD handles_before = handle_snapshot("round-begin"); CHECK(owned_count == 0);
    DWORD supervisor = GetCurrentProcessId();
    Channel unrelated = new_channel(offset+0); Process sibling = launch(NULL, L"wait", unrelated.base, 0); ready(unrelated, sibling);
    DWORD sibling_handles = handle_snapshot("sibling-ready"); CHECK(owned_count == 7);
    Channel c = new_channel(offset+1); HANDLE job = new_job(); Process p = launch(job, L"wait", c.base, 0);
    member(sibling, job, FALSE); ready(c, p); CHECK(SetEvent(c.stop)); completed(c, p); empty_job(job); report("graceful", p, exit_code(p)); close_handle(p.process); close_handle(job); channel_close(c); alive(sibling); CHECK(owned_count == 7); DWORD h = handle_snapshot("scenario-clean"); if (measured) CHECK(h == sibling_handles);

    c = new_channel(offset+2); job = new_job(); p = launch(job, L"wait", c.base, 0);
    member(sibling, job, FALSE); ready(c, p); CHECK(WaitForSingleObject(p.process, 100) == WAIT_TIMEOUT); CHECK(TerminateJobObject(job, DEADLINE_CODE)); interrupted(c, p); CHECK(exit_code(p) == DEADLINE_CODE); empty_job(job); report("deadline", p, exit_code(p)); close_handle(p.process); close_handle(job); channel_close(c); alive(sibling); CHECK(owned_count == 7); h = handle_snapshot("scenario-clean"); if (measured) CHECK(h == sibling_handles);

    c = new_channel(offset+3); job = new_job(); p = launch(job, L"wait", c.base, 0);
    member(sibling, job, FALSE); ready(c, p); close_handle(job); interrupted(c, p); report("last-handle-close", p, exit_code(p)); close_handle(p.process); channel_close(c); alive(sibling); CHECK(owned_count == 7); h = handle_snapshot("scenario-clean"); if (measured) CHECK(h == sibling_handles);

    c = new_channel(offset+4); job = new_job(); p = launch(job, L"tree", c.base, supervisor); Process grandchild = received(c);
    member(grandchild, job, TRUE); member(sibling, job, FALSE); wait_exit(p); CHECK(exit_code(p) == 17); alive(grandchild); close_handle(job); interrupted(c, grandchild); report("worker-first-descendant", grandchild, exit_code(grandchild)); close_handle(p.process); close_handle(grandchild.process); channel_close(c); alive(sibling); CHECK(owned_count == 7); h = handle_snapshot("scenario-clean"); if (measured) CHECK(h == sibling_handles);

    for (unsigned i = 0; i < 2; ++i) {
        c = new_channel(offset+5+i); Process owner = launch(NULL, L"owner", c.base, supervisor); Process child = received(c);
        alive(owner); alive(child);
        if (i == 0) CHECK(SetEvent(c.owner_exit));
        else CHECK(TerminateProcess(owner.process, DEADLINE_CODE));
        wait_exit(owner); CHECK(exit_code(owner) == (i ? DEADLINE_CODE : 23)); interrupted(c, child);
        report(i ? "owner-abrupt-exit" : "owner-normal-exit", child, exit_code(child)); close_handle(owner.process); close_handle(child.process); channel_close(c); alive(sibling); CHECK(owned_count == 7); h = handle_snapshot("scenario-clean"); if (measured) CHECK(h == sibling_handles);
    }
    CHECK(SetEvent(unrelated.stop)); completed(unrelated, sibling); report("unrelated-sibling-survived", sibling, exit_code(sibling)); close_handle(sibling.process); channel_close(unrelated);
    CHECK(owned_count == 0); DWORD handles_after = handle_snapshot("round-end");
    if (measured) { CHECK(handles_before == handles_after); printf("PASS handle-balance before=%lu after=%lu explicit=0\n", (unsigned long)handles_before, (unsigned long)handles_after); }
    else printf("COLD handle-count before=%lu after=%lu explicit=0\n", (unsigned long)handles_before, (unsigned long)handles_after);
    fflush(stdout); return handles_after;
}
int wmain(int argc, wchar_t **argv) {
    DWORD len = GetModuleFileNameW(NULL, self, sizeof(self)/sizeof(self[0])); CHECK(len && len < sizeof(self)/sizeof(self[0]));
    if (argc == 4) return worker(argv[1], argv[2], (DWORD)wcstoul(argv[3], NULL, 10));
    CHECK(argc == 1);
    printf("Windows native job custody probe\n"); fflush(stdout);
    DWORD cold = run_round(0, FALSE);
    CHECK(handle_snapshot("warmed-baseline") == cold);
    run_round(10, TRUE);
    return 0;
}
