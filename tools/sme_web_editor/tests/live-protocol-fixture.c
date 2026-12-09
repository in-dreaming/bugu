/* Supervisor protocol fixture only. Not Bugu/audio qualification evidence. */
#include <stdio.h>
#include <string.h>
#include <unistd.h>
static void pcm(int bytes){char block[2048]={0};for(int i=0;i<bytes;i+=sizeof block)fwrite(block,1,sizeof block,stdout);fflush(stdout);}
int main(int argc,char **argv){
 const char *mode=argc==3?argv[2]:"";
 if(!strcmp(mode,"null")){fputs("null\n",stderr);return 0;}
 fputs("{\"event\":\"ready\",\"sample_rate\":48000,\"channels\":2,\"block_frames\":256,\"format\":\"f32le\",\"initial_only\":true,\"backend\":\"null_callback\"}\n",stderr);
 fputs("{\"event\":\"start\",\"terminal\":\"executed\",\"frame\":256}\n",stderr);
 if(!strncmp(mode,"graceful",8)){
  pcm(2048);
  char input;while(read(0,&input,1)>0){}
  if(!strcmp(mode,"graceful-invalid"))fputs("null\n",stderr);
  if(!strcmp(mode,"graceful-flood"))pcm(262144);else pcm(2048);
  fputs("{\"event\":\"stop\",\"terminal\":\"executed\",\"frame\":512}\n",stderr);
 }
 if(!strcmp(mode,"flood")){char block[8192]={0};for(int i=0;i<32;i++)fwrite(block,1,sizeof block,stdout);fflush(stdout);}
 fputs("{\"event\":\"closed\",\"cleanup_complete\":true,\"worker_joined\":true,\"provider_live\":0}\n",stderr);
 if(!strcmp(mode,"tail"))fputs("trailing-invalid",stderr);
 return !strcmp(mode,"exit-fail")?2:0;
}
