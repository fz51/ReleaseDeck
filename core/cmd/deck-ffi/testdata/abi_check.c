#include <dlfcn.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define REQUEST "{\"v\":1,\"op\":\"plan\",\"deps\":[[1],[]],\"sizes\":[3,5]}"
#define LENGTH ((int32_t)(sizeof(REQUEST)-1))
typedef int32_t (*handler)(uint8_t *, int32_t, uint8_t *, int32_t);
struct packet { uint8_t before[16], bytes[65536], after[16]; };
struct task { handler call; const uint8_t *expected; int32_t length; int failed; };
static int guards(const struct packet *p) {
  for (int i=0;i<16;i++) if(p->before[i]!=0xa5 || p->after[i]!=0xa5) return 0;
  return 1;
}
static void *parallel(void *argument) {
  struct task *t=argument;
  struct packet *p=malloc(sizeof(*p));
  if (!p) { t->failed=1; return NULL; }
  for (int i=0;i<25;i++) {
    uint8_t input[]=REQUEST;
    memset(p,0xa5,sizeof(*p));
    int32_t n=t->call(input,LENGTH,p->bytes,65536);
    if(n!=t->length || !guards(p) || memcmp(p->bytes,t->expected,(size_t)n)) {
      t->failed=1; break;
    }
  }
  free(p); return NULL;
}

#define TRANSFORM_INPUT 2097189
#define TRANSFORM_OUTPUT 65660
#define BOX_OUTPUT 65552
#define HASH_STATE 108
#define HASH_HEADER (BOX_HEADER+8+HASH_STATE)
#define BOX_HEADER 61
#define MATCH_HEADER 37
#define FRAME 65536
struct transformed {
  uint8_t before[16], bytes[TRANSFORM_OUTPUT], after[16];
};
struct transform_task { handler call; int id, failed; };
#define TRANSFORM_CHECK(c) do { if (!(c)) { \
  fprintf(stderr,"RDTransform ABI check failed at line %d\n",__LINE__); \
  return 0; \
} } while (0)

static int filled(const void *memory,size_t size) {
  const uint8_t *p=memory;
  for(size_t i=0;i<size;i++) if(p[i]!=0xa5) return 0;
  return 1;
}
static int intact(const struct transformed *p,int32_t size) {
  return size>=0 && size<=TRANSFORM_OUTPUT &&
    filled(p->before,sizeof(p->before)) && filled(p->after,sizeof(p->after)) &&
    filled(p->bytes+size,sizeof(p->bytes)-(size_t)size);
}
static int rejected(handler call,uint8_t *input,int32_t length,int32_t capacity,int32_t status) {
  struct transformed out;
  memset(&out,0xa5,sizeof(out));
  int32_t n=call(input,length,out.bytes,capacity);
  return n<0 && (!status || n==status) && filled(&out,sizeof(out));
}
static size_t unhex(uint8_t *out,const char *text) {
  const char *digits="0123456789abcdef";
  size_t n=strlen(text)/2;
  for(size_t i=0;i<n;i++)
    out[i]=(uint8_t)((strchr(digits,text[2*i])-digits)*16+
                    (strchr(digits,text[2*i+1])-digits));
  return n;
}
static void request_header(uint8_t *p,int op,int id,int sequence) {
  memcpy(p,"RDC1",4); p[4]=(uint8_t)op;
  for(int i=0;i<32;i++) p[5+i]=(uint8_t)(i*7+id);
  for(int i=0;i<24;i++) p[37+i]=(uint8_t)(i*11+sequence);
}
static int overlap_transform(handler call,const uint8_t *request,int32_t length,
                             const uint8_t *result,int32_t result_length,
                             size_t input_offset,size_t output_offset) {
  size_t size=input_offset+(size_t)length;
  if(size<output_offset+TRANSFORM_OUTPUT) size=output_offset+TRANSFORM_OUTPUT;
  size+=32;
  uint8_t *work=malloc(size),*expected=malloc(size);
  TRANSFORM_CHECK(work && expected);
  memset(work,0xa5,size);
  memcpy(work+16+input_offset,request,(size_t)length);
  memcpy(expected,work,size);
  memcpy(expected+16+output_offset,result,(size_t)result_length);
  int32_t n=call(work+16+input_offset,length,work+16+output_offset,TRANSFORM_OUTPUT);
  int ok=n==result_length && !memcmp(work,expected,size);
  free(work); free(expected);
  TRANSFORM_CHECK(ok);
  return 1;
}

static void put32(uint8_t *p,uint32_t value) {
  p[0]=(uint8_t)(value>>24); p[1]=(uint8_t)(value>>16);
  p[2]=(uint8_t)(value>>8); p[3]=(uint8_t)value;
}
static void hash_header(uint8_t *p,int op,int id,int sequence,
                        uint32_t offset,uint32_t total,const uint8_t *state) {
  request_header(p,op,id,sequence);
  put32(p+BOX_HEADER,offset); put32(p+BOX_HEADER+4,total);
  if(state) memcpy(p+BOX_HEADER+8,state,HASH_STATE);
  else memset(p+BOX_HEADER+8,0,HASH_STATE);
}
static int check_fused_transform(handler call) {
  const int32_t capacity=HASH_HEADER+BOX_OUTPUT;
  uint8_t *request=calloc((size_t)capacity,1),*snapshot=malloc((size_t)capacity);
  uint8_t *expected=malloc(TRANSFORM_OUTPUT),*first=malloc(TRANSFORM_OUTPUT);
  struct transformed *out=malloc(sizeof(*out));
  uint8_t digest[32],last_cipher[17];
  TRANSFORM_CHECK(request && snapshot && expected && first && out);
  unhex(digest,"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");

  /* A one-frame transfer hashes plaintext, and keeps the original wire cipher. */
  request_header(request,1,67,1);
  memcpy(request+BOX_HEADER,"abc",3);
  memset(out,0xa5,sizeof(*out));
  TRANSFORM_CHECK(call(request,BOX_HEADER+3,out->bytes,TRANSFORM_OUTPUT)==19 &&
    intact(out,19));
  memcpy(first,out->bytes,19);
  memcpy(expected,first,19); memcpy(expected+19,digest,32);
  hash_header(request,4,67,1,0,3,NULL);
  memcpy(request+HASH_HEADER,"abc",3);
  memcpy(snapshot,request,HASH_HEADER+3);
  memset(out,0xa5,sizeof(*out));
  TRANSFORM_CHECK(call(request,HASH_HEADER+3,out->bytes,51)==51 &&
    intact(out,51) && !memcmp(out->bytes,expected,51) &&
    !memcmp(request,snapshot,HASH_HEADER+3));
  TRANSFORM_CHECK(rejected(call,request,HASH_HEADER+3,50,-2));
  for(size_t shift=0;shift<=7;shift+=7)
    TRANSFORM_CHECK(overlap_transform(call,request,HASH_HEADER+3,expected,51,0,shift));

  hash_header(request,5,67,1,0,3,NULL);
  memcpy(request+HASH_HEADER,first,19);
  memcpy(expected,"abc",3); memcpy(expected+3,digest,32);
  memcpy(snapshot,request,HASH_HEADER+19);
  memset(out,0xa5,sizeof(*out));
  TRANSFORM_CHECK(call(request,HASH_HEADER+19,out->bytes,35)==35 &&
    intact(out,35) && !memcmp(out->bytes,expected,35) &&
    !memcmp(request,snapshot,HASH_HEADER+19));
  TRANSFORM_CHECK(rejected(call,request,HASH_HEADER+19,34,-2));
  TRANSFORM_CHECK(overlap_transform(call,request,HASH_HEADER+19,expected,35,0,0));
  TRANSFORM_CHECK(overlap_transform(call,request,HASH_HEADER+19,expected,35,0,7));
  TRANSFORM_CHECK(overlap_transform(call,request,HASH_HEADER+19,expected,35,7,0));
  const int changes[]={5,37,BOX_HEADER+8,HASH_HEADER,HASH_HEADER+18};
  for(size_t i=0;i<sizeof(changes)/sizeof(changes[0]);i++) {
    request[changes[i]]^=1;
    TRANSFORM_CHECK(rejected(call,request,HASH_HEADER+19,TRANSFORM_OUTPUT,0));
    request[changes[i]]^=1;
  }
  put32(request+BOX_HEADER,1);
  TRANSFORM_CHECK(rejected(call,request,HASH_HEADER+19,TRANSFORM_OUTPUT,0));
  put32(request+BOX_HEADER,0);
  put32(request+BOX_HEADER+4,0);
  TRANSFORM_CHECK(rejected(call,request,HASH_HEADER+19,TRANSFORM_OUTPUT,0));
  put32(request+BOX_HEADER+4,UINT32_C(2147483649));
  TRANSFORM_CHECK(rejected(call,request,HASH_HEADER+19,TRANSFORM_OUTPUT,0));
  put32(request+BOX_HEADER+4,3);
  TRANSFORM_CHECK(rejected(call,request,HASH_HEADER,TRANSFORM_OUTPUT,0));
  TRANSFORM_CHECK(rejected(call,request,HASH_HEADER+16,TRANSFORM_OUTPUT,0));

  /* Full nonterminal output reaches exactly 65660 bytes. Continue the returned
     opaque state with a new nonce, then compare an independently fixed SHA. */
  unhex(digest,"2c62c31da6250a606fdadbba23423f7ebf4f051b7a2af933f9a54ae52db39172");
  hash_header(request,4,71,0,0,FRAME+1,NULL);
  memset(request+HASH_HEADER,0,FRAME);
  memcpy(snapshot,request,HASH_HEADER+FRAME);
  memset(out,0xa5,sizeof(*out));
  TRANSFORM_CHECK(call(request,HASH_HEADER+FRAME,out->bytes,TRANSFORM_OUTPUT)==TRANSFORM_OUTPUT &&
    intact(out,TRANSFORM_OUTPUT) &&
    !memcmp(request,snapshot,HASH_HEADER+FRAME));
  memcpy(first,out->bytes,TRANSFORM_OUTPUT);
  TRANSFORM_CHECK(rejected(call,request,HASH_HEADER+FRAME,TRANSFORM_OUTPUT-1,-2));
  TRANSFORM_CHECK(rejected(call,request,HASH_HEADER+FRAME-1,TRANSFORM_OUTPUT,0));
  TRANSFORM_CHECK(rejected(call,request,HASH_HEADER+FRAME+1,TRANSFORM_OUTPUT,0));
  hash_header(request,4,71,1,FRAME,FRAME+1,first+BOX_OUTPUT);
  request[HASH_HEADER]='b';
  memset(out,0xa5,sizeof(*out));
  TRANSFORM_CHECK(call(request,HASH_HEADER+1,out->bytes,49)==49 &&
    intact(out,49) && !memcmp(out->bytes+17,digest,32));
  memcpy(last_cipher,out->bytes,17);

  hash_header(request,5,71,0,0,FRAME+1,NULL);
  memcpy(request+HASH_HEADER,first,BOX_OUTPUT);
  memset(expected,0,FRAME);
  memset(out,0xa5,sizeof(*out));
  TRANSFORM_CHECK(call(request,HASH_HEADER+BOX_OUTPUT,out->bytes,TRANSFORM_OUTPUT)==FRAME+HASH_STATE &&
    intact(out,FRAME+HASH_STATE) && !memcmp(out->bytes,expected,FRAME) &&
    !memcmp(out->bytes+FRAME,first+BOX_OUTPUT,HASH_STATE));
  hash_header(request,5,71,1,FRAME,FRAME+1,out->bytes+FRAME);
  memcpy(request+HASH_HEADER,last_cipher,17);
  memset(out,0xa5,sizeof(*out));
  TRANSFORM_CHECK(call(request,HASH_HEADER+17,out->bytes,33)==33 &&
    intact(out,33) && out->bytes[0]=='b' && !memcmp(out->bytes+1,digest,32));
  free(request); free(snapshot); free(expected); free(first); free(out);
  return 1;
}

static void *parallel_transform(void *argument) {
  struct transform_task *task=argument;
  uint8_t *request=malloc(BOX_HEADER+TRANSFORM_OUTPUT);
  uint8_t *plain=malloc(FRAME);
  struct transformed *out=malloc(sizeof(*out));
  if(!request || !plain || !out) { task->failed=1; goto done; }
  for(int round=0;round<25;round++) {
    int32_t length=round%3==0 ? 1 : round%3==1 ? 4096 : FRAME;
    request_header(request,1,task->id+1,round);
    for(int32_t i=0;i<length;i++) plain[i]=(uint8_t)(i*17+task->id+round);
    memcpy(request+BOX_HEADER,plain,(size_t)length);
    memset(out,0xa5,sizeof(*out));
    int32_t n=task->call(request,BOX_HEADER+length,out->bytes,TRANSFORM_OUTPUT);
    if(n!=length+16 || !intact(out,n)) { task->failed=1; break; }
    request[4]=2;
    memcpy(request+BOX_HEADER,out->bytes,(size_t)n);
    request[5]^=1;
    if(!rejected(task->call,request,BOX_HEADER+n,TRANSFORM_OUTPUT,0)) {
      task->failed=1; break;
    }
    request[5]^=1;
    memset(out,0xa5,sizeof(*out));
    n=task->call(request,BOX_HEADER+n,out->bytes,TRANSFORM_OUTPUT);
    if(n!=length || !intact(out,n) || memcmp(out->bytes,plain,(size_t)length)) {
      task->failed=1; break;
    }
  }
done:
  free(request); free(plain); free(out);
  return NULL;
}
static int check_transform(handler call) {
  uint8_t *request=malloc(TRANSFORM_INPUT+1);
  uint8_t *snapshot=malloc(BOX_HEADER+TRANSFORM_OUTPUT);
  uint8_t *plain=malloc(FRAME);
  uint8_t *cipher=malloc(TRANSFORM_OUTPUT);
  struct transformed *out=malloc(sizeof(*out));
  TRANSFORM_CHECK(request && snapshot && plain && cipher && out);
  memset(request,0,TRANSFORM_INPUT+1);

  /* Independent NaCl vector, also shipped in the pinned pinenacl tests. */
  request_header(request,1,0,0);
  unhex(request+5,"1b27556473e985d462cd51197a9a46c76009549eac6474f206c4ee0844f68389");
  unhex(request+37,"69696ee955b62b73cd62bda875fc73d68219e0036b7a0b37");
  int32_t plain_length=(int32_t)unhex(plain,
    "be075fc53c81f2d5cf141316ebeb0c7b5228c52a4c62cbd44b66849b64244ffce5e"
    "cbaaf33bd751a1ac728d45e6c61296cdc3c01233561f41db66cce314adb310e3be8"
    "250c46f06dceea3a7fa1348057e2f6556ad6b1318a024a838f21af1fde048977eb4"
    "8f59ffd4924ca1c60902e52f0a089bc76897040e082f937763848645e0705");
  int32_t cipher_length=(int32_t)unhex(cipher,
    "f3ffc7703f9400e52a7dfb4b3d3305d98e993b9f48681273c29650ba32fc76ce483"
    "32ea7164d96a4476fb8c531a1186ac0dfc17c98dce87b4da7f011ec48c97271d2c2"
    "0f9b928fe2270d6fb863d51738b48eeee314a7cc8ab932164548e526ae902243685"
    "17acfeabd6bb3732bc0e9da99832b61ca01b6de56244a9e88d5f9b37973f622a43d"
    "14a6599b1f654cb45a74e355a5");
  memcpy(request+BOX_HEADER,plain,(size_t)plain_length);
  int32_t length=BOX_HEADER+plain_length;
  memcpy(snapshot,request,(size_t)length);
  memset(out,0xa5,sizeof(*out));
  TRANSFORM_CHECK(call(request,length,out->bytes,TRANSFORM_OUTPUT)==cipher_length &&
    intact(out,cipher_length) && !memcmp(out->bytes,cipher,(size_t)cipher_length) &&
    !memcmp(request,snapshot,(size_t)length));
  for(size_t shift=0;shift<=7;shift+=7) {
    TRANSFORM_CHECK(overlap_transform(call,request,length,cipher,cipher_length,0,shift));
    TRANSFORM_CHECK(overlap_transform(call,request,length,cipher,cipher_length,shift,0));
  }
  TRANSFORM_CHECK(rejected(call,NULL,1,TRANSFORM_OUTPUT,-1));
  TRANSFORM_CHECK(rejected(call,request,-1,TRANSFORM_OUTPUT,-1));
  TRANSFORM_CHECK(rejected(call,request,TRANSFORM_INPUT+1,TRANSFORM_OUTPUT,-1));
  TRANSFORM_CHECK(rejected(call,request,length,-1,-1));
  TRANSFORM_CHECK(rejected(call,request,length,TRANSFORM_OUTPUT+1,-1));
  TRANSFORM_CHECK(rejected(call,request,length,cipher_length-1,-2));
  TRANSFORM_CHECK(rejected(call,request,length,0,-2));
  TRANSFORM_CHECK(call(request,length,NULL,0)==-2);
  TRANSFORM_CHECK(call(request,length,NULL,1)==-1);
  TRANSFORM_CHECK(rejected(call,NULL,0,0,0));
  TRANSFORM_CHECK(call(NULL,0,NULL,0)<0);

  request[4]=2;
  memcpy(request+BOX_HEADER,cipher,(size_t)cipher_length);
  length=BOX_HEADER+cipher_length;
  memset(out,0xa5,sizeof(*out));
  TRANSFORM_CHECK(call(request,length,out->bytes,plain_length)==plain_length &&
    intact(out,plain_length) && !memcmp(out->bytes,plain,(size_t)plain_length));
  TRANSFORM_CHECK(rejected(call,request,length,plain_length-1,-2));
  const int changes[]={5,36,37,60,BOX_HEADER,BOX_HEADER+15,length-1};
  for(size_t i=0;i<sizeof(changes)/sizeof(changes[0]);i++) {
    request[changes[i]]^=1;
    TRANSFORM_CHECK(rejected(call,request,length,TRANSFORM_OUTPUT,0));
    request[changes[i]]^=1;
  }
  TRANSFORM_CHECK(overlap_transform(call,request,length,plain,plain_length,0,0));
  TRANSFORM_CHECK(overlap_transform(call,request,length,plain,plain_length,0,7));
  TRANSFORM_CHECK(overlap_transform(call,request,length,plain,plain_length,7,0));
  request[0]^=1;
  TRANSFORM_CHECK(rejected(call,request,length,TRANSFORM_OUTPUT,0));
  request[0]^=1;
  request[4]=6;
  TRANSFORM_CHECK(rejected(call,request,length,TRANSFORM_OUTPUT,0));
  for(int op=1;op<=2;op++) {
    request[4]=(uint8_t)op;
    TRANSFORM_CHECK(rejected(call,request,BOX_HEADER,TRANSFORM_OUTPUT,0));
  }
  request[4]=2;
  TRANSFORM_CHECK(rejected(call,request,BOX_HEADER+16,TRANSFORM_OUTPUT,0));
  TRANSFORM_CHECK(rejected(call,request,BOX_HEADER+BOX_OUTPUT+1,TRANSFORM_OUTPUT,0));
  request[4]=1;
  TRANSFORM_CHECK(rejected(call,request,BOX_HEADER+FRAME+1,TRANSFORM_OUTPUT,0));
  TRANSFORM_CHECK(rejected(call,request,4,TRANSFORM_OUTPUT,0));

  const int32_t sizes[]={1,15,16,31,32,63,64,65,4095,4096,4097,FRAME-1,FRAME};
  for(size_t i=0;i<sizeof(sizes)/sizeof(sizes[0]);i++) {
    int32_t size=sizes[i];
    request_header(request,1,31,(int)i);
    for(int32_t j=0;j<size;j++) plain[j]=(uint8_t)(j*17+i);
    memcpy(request+BOX_HEADER,plain,(size_t)size);
    memcpy(snapshot,request,BOX_HEADER+(size_t)size);
    memset(out,0xa5,sizeof(*out));
    TRANSFORM_CHECK(call(request,BOX_HEADER+size,out->bytes,size+16)==size+16 &&
      intact(out,size+16) && !memcmp(request,snapshot,BOX_HEADER+(size_t)size));
    request[4]=2;
    memcpy(request+BOX_HEADER,out->bytes,(size_t)size+16);
    memcpy(snapshot,request,BOX_HEADER+(size_t)size+16);
    memset(out,0xa5,sizeof(*out));
    TRANSFORM_CHECK(call(request,BOX_HEADER+size+16,out->bytes,size)==size &&
      intact(out,size) && !memcmp(out->bytes,plain,(size_t)size) &&
      !memcmp(request,snapshot,BOX_HEADER+(size_t)size+16));
  }

  memcpy(request,"RDC1",4); request[4]=3;
  unhex(request+5,"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
  memcpy(request+MATCH_HEADER,"abc",3);
  memcpy(snapshot,request,MATCH_HEADER+3);
  memset(out,0xa5,sizeof(*out));
  TRANSFORM_CHECK(call(request,MATCH_HEADER+3,out->bytes,1)==1 &&
    out->bytes[0]==1 && intact(out,1) && !memcmp(request,snapshot,MATCH_HEADER+3));
  TRANSFORM_CHECK(overlap_transform(call,request,MATCH_HEADER+3,(const uint8_t *)"\1",1,0,0));
  TRANSFORM_CHECK(overlap_transform(call,request,MATCH_HEADER+3,(const uint8_t *)"\1",1,7,0));
  TRANSFORM_CHECK(rejected(call,request,MATCH_HEADER+3,0,-2));
  TRANSFORM_CHECK(rejected(call,request,MATCH_HEADER,TRANSFORM_OUTPUT,0));
  request[MATCH_HEADER+2]^=1;
  memset(out,0xa5,sizeof(*out));
  TRANSFORM_CHECK(call(request,MATCH_HEADER+3,out->bytes,1)==1 &&
    out->bytes[0]==0 && intact(out,1));
  unhex(request+5,"ca978112ca1bbdcafac231b39a23dc4da786eff8147c4e72b9807785afee48bb");
  request[MATCH_HEADER]='a';
  memset(out,0xa5,sizeof(*out));
  TRANSFORM_CHECK(call(request,MATCH_HEADER+1,out->bytes,1)==1 &&
    out->bytes[0]==1 && intact(out,1));
  memset(request+MATCH_HEADER,0,TRANSFORM_INPUT-MATCH_HEADER);
  unhex(request+5,"5647f05ec18958947d32874eeb788fa396a05d0bab7c1b71f112ceb7e9b31eee");
  memset(out,0xa5,sizeof(*out));
  TRANSFORM_CHECK(call(request,TRANSFORM_INPUT,out->bytes,1)==1 &&
    out->bytes[0]==1 && intact(out,1));

  TRANSFORM_CHECK(check_fused_transform(call));
  pthread_t threads[8]; struct transform_task tasks[8];
  for(int i=0;i<8;i++) {
    tasks[i]=(struct transform_task){call,i,0};
    TRANSFORM_CHECK(!pthread_create(&threads[i],NULL,parallel_transform,&tasks[i]));
  }
  for(int i=0;i<8;i++)
    TRANSFORM_CHECK(!pthread_join(threads[i],NULL) && !tasks[i].failed);
  free(request); free(snapshot); free(plain); free(cipher); free(out);
  return 1;
}

int main(int argc,char **argv) {
  if(argc!=2) return 2;
  void *library=dlopen(argv[1],RTLD_NOW|RTLD_LOCAL);
  if(!library) { fputs("cannot load bridge\n",stderr); return 3; }
  handler call=(handler)dlsym(library,"RDHandle");
  if(!call) return 4;
  handler transform=(handler)dlsym(library,"RDTransform");
  if(!transform) return 15;
  struct packet *p=malloc(sizeof(*p));
  if(!p) return 5;
  memset(p,0xa5,sizeof(*p));
  uint8_t input[]=REQUEST;
  int32_t n=call(input,LENGTH,p->bytes,65536);
  if(n<0 || n>65536 || !guards(p) || memcmp(input,REQUEST,(size_t)LENGTH)) return 6;
  const char *plan="{\"v\":1,\"ok\":true,\"order\":[1,0],\"dependencies\":[[1],[]],\"total\":8}";
  if(n!=(int32_t)strlen(plan) || memcmp(p->bytes,plan,(size_t)n) || p->bytes[n]!=0xa5) return 14;
  uint8_t *expected=malloc((size_t)n+1);
  if(!expected) return 7;
  memcpy(expected,p->bytes,(size_t)n);
  if(call(NULL,1,p->bytes,65536)!=-1 || call(input,-1,p->bytes,65536)!=-1 ||
     call(input,65537,p->bytes,65536)!=-1 || call(input,LENGTH,NULL,65536)!=-1 ||
     call(input,LENGTH,p->bytes,-1)!=-1 || call(input,LENGTH,p->bytes,65537)!=-1) return 8;
  if(!guards(p) || memcmp(expected,p->bytes,(size_t)n)) return 9;
  if(n>0 && call(input,LENGTH,p->bytes,0)!=-2) return 10;
  memcpy(p->bytes,REQUEST,(size_t)LENGTH);
  if(call(p->bytes,LENGTH,p->bytes,65536)!=n || memcmp(p->bytes,expected,(size_t)n) || !guards(p)) return 11;
  pthread_t threads[8]; struct task tasks[8];
  for(int i=0;i<8;i++) {
    tasks[i]=(struct task){call,expected,n,0};
    if(pthread_create(&threads[i],NULL,parallel,&tasks[i])) return 12;
  }
  for(int i=0;i<8;i++) {
    if(pthread_join(threads[i],NULL) || tasks[i].failed) return 13;
  }
  if(!check_transform(transform)) return 16;
  /* Go runtime libraries stay loaded for the process lifetime; do not dlclose. */
  free(expected); free(p);
  puts("C ABI OK: RDHandle + RDTransform, fused hashes, vectors, bounds, overlap, 400 concurrent rounds");
  return 0;
}
