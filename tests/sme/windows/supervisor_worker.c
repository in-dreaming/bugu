/* Non-musical test-only process for supervisor cancellation/cleanup witness. */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <wchar.h>
#include <io.h>
#include <fcntl.h>
#define CHECK(x) do { if (!(x)) return 90; } while(0)
int wmain(int argc,wchar_t **argv){
    if(argc<2)return 90;
    CHECK(_setmode(_fileno(stdout),_O_BINARY)!=-1);
    if(!wcscmp(argv[1],L"hang")){
        printf("{\"ready\":true,\"pid\":%lu,\"published\":true}\n",(unsigned long)GetCurrentProcessId());fflush(stdout);
        if(argc==3)CHECK(SetEvent((HANDLE)(uintptr_t)_wcstoui64(argv[2],NULL,10)));
        Sleep(60000);return 91;
    }
    if(!wcscmp(argv[1],L"log")){
        for(unsigned i=0;i<16384;++i){fputs("0123456789abcdef",stdout);fputs("0123456789abcdef",stderr);}fflush(stdout);fflush(stderr);Sleep(60000);return 91;
    }
    if(!wcscmp(argv[1],L"argv")){
        for(int i=2;i<argc;++i){int n=WideCharToMultiByte(CP_UTF8,WC_ERR_INVALID_CHARS,argv[i],-1,NULL,0,NULL,NULL);CHECK(n>0&&n<1024);char b[1024];CHECK(WideCharToMultiByte(CP_UTF8,WC_ERR_INVALID_CHARS,argv[i],-1,b,n,NULL,NULL)==n);printf("%d:",n-1);CHECK(fwrite(b,1,n-1,stdout)==(size_t)(n-1));fputc('\n',stdout);}fflush(stdout);return 0;
    }
    if(!wcscmp(argv[1],L"watch")&&argc==3){
        DWORD pid=(DWORD)wcstoul(argv[2],NULL,10);HANDLE p=OpenProcess(SYNCHRONIZE|PROCESS_QUERY_LIMITED_INFORMATION,FALSE,pid);CHECK(p&&GetProcessId(p)==pid);
        CHECK(WaitForSingleObject(p,0)==WAIT_TIMEOUT);puts("watch-ready");fflush(stdout);CHECK(WaitForSingleObject(p,15000)==WAIT_OBJECT_0);DWORD code;CHECK(GetExitCodeProcess(p,&code));printf("watch-exit=%lu\n",(unsigned long)code);fflush(stdout);CHECK(CloseHandle(p));return 0;
    }
    if(!wcscmp(argv[1],L"env")){
        wchar_t secret[256],temp[4096],cwd[4096];
        DWORD secret_len=GetEnvironmentVariableW(L"BUGU_PRIVATE_ENV_WITNESS",secret,256);
        DWORD temp_len=GetEnvironmentVariableW(L"TEMP",temp,4096);
        DWORD cwd_len=GetCurrentDirectoryW(4096,cwd);
        BOOL good=secret_len==0&&temp_len>0&&temp_len<4096&&cwd_len>0&&cwd_len<4096&&!_wcsicmp(temp,cwd);
        printf("{\"secretAbsent\":%s,\"tempIsCwd\":%s}\n",secret_len==0?"true":"false",good?"true":"false");
        return good?0:91;
    }
    if(!wcscmp(argv[1],L"tree")){
        SECURITY_ATTRIBUTES sa={sizeof(sa),NULL,TRUE};HANDLE ready=CreateEventW(&sa,TRUE,FALSE,NULL);CHECK(ready);
        wchar_t self[32768],cmd[32768];DWORD len=GetModuleFileNameW(NULL,self,32768);CHECK(len&&len<32768);CHECK(swprintf(cmd,32768,L"\"%ls\" hang %llu",self,(unsigned long long)(uintptr_t)ready)>0);
        STARTUPINFOW si={0};si.cb=sizeof(si);PROCESS_INFORMATION pi={0};CHECK(CreateProcessW(self,cmd,NULL,NULL,TRUE,CREATE_NO_WINDOW,NULL,NULL,&si,&pi));
        CHECK(WaitForSingleObject(ready,10000)==WAIT_OBJECT_0);
        /* The descendant signaled our inherited ready event. Its standard
         * output is not guaranteed inherited without STARTF_USESTDHANDLES.
         * Record this independently on the direct worker output. */
        printf("{\"ready\":true,\"descendantPid\":%lu}\n",(unsigned long)pi.dwProcessId);fflush(stdout);
        CHECK(CloseHandle(ready));CHECK(CloseHandle(pi.hProcess));CHECK(CloseHandle(pi.hThread));return 17;
    }
    return 90;
}
