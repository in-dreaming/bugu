/* Synthetic pipe-protocol fixture, never native runtime qualification. */
#include <stdio.h>
#include <string.h>
int main(int argc,char **argv){
 const char *mode=argc>2?argv[2]:"normal";
 fprintf(stderr,"{\"event\":\"ready\",\"profile\":\"bugu.sme.ordinary-graph-edge-live/v1\",\"sample_rate\":48000,\"channels\":2,\"block_frames\":256,\"format\":\"f32le\",\"initial_only\":false,\"selected_edge\":true,\"backend\":\"null_callback\",\"edge_id\":\"0000000000000001\",\"source_state_id\":\"0000000000000002\",\"target_state_id\":\"0000000000000003\"}\n");
 fprintf(stderr,"{\"event\":\"start\",\"terminal\":\"executed\",\"frame\":256}\n");fflush(stderr);
 float block[512]={0};fwrite(block,sizeof(block),1,stdout);fflush(stdout);
 char line[64];while(fgets(line,sizeof(line),stdin)){
  if(!strcmp(mode,"not-submitted")){fprintf(stderr,"{\"event\":\"command_not_submitted\",\"sequence\":1,\"edge_id\":\"0000000000000001\",\"reason\":\"stopped_before_ticket\"}\n");fflush(stderr);break;}
  fprintf(stderr,"{\"event\":\"transition\",\"sequence\":1,\"edge_id\":\"0000000000000001\",\"terminal\":\"executed\",\"frame\":%d}\n",!strcmp(mode,"off-grid")?96257:96256);
  fprintf(stderr,"{\"event\":\"settled\",\"sequence\":1,\"edge_id\":\"0000000000000001\",\"frame\":%d}\n",!strcmp(mode,"early-settled")?96256:102400);fflush(stderr);
 }
 fprintf(stderr,"{\"event\":\"stop\",\"terminal\":\"executed\",\"frame\":200000}\n{\"event\":\"closed\",\"cleanup_complete\":true,\"worker_joined\":true,\"provider_live\":0}\n");fflush(stderr);return 0;
}
