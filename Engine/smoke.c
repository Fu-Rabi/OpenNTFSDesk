#include "DeskEngine.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/wait.h>
#include <sys/stat.h>
static int checks;
#define CHECK(x) do { checks++; if (!(x)) { fprintf(stderr,"FAIL line %d: %s (errno %d %s)\n",__LINE__,#x,errno,strerror(errno)); exit(1); } } while(0)
static int entries(void *ctx,const char *name,const DeskStat *st){int *n=ctx;(*n)++;CHECK(name&&name[0]&&st->inode>=16);return 0;}
static int cancel(void *ctx,const char *name,const DeskStat *st){(void)ctx;(void)name;(void)st;return 1;}
int main(int argc,char **argv){CHECK(argc==3);const char *image=argv[1];int fd=open(image,O_CREAT|O_EXCL|O_RDWR,0600);CHECK(fd>=0);CHECK(ftruncate(fd,64*1024*1024)==0);CHECK(close(fd)==0);
 pid_t pid=fork();CHECK(pid>=0);if(!pid){execl(argv[2],argv[2],"-F","-Q","-L","DeskSmoke",image,(char*)NULL);_exit(127);}int status;CHECK(waitpid(pid,&status,0)==pid);CHECK(WIFEXITED(status)&&WEXITSTATUS(status)==0);
 int err=0;DeskEngine *e=desk_open(image,&err);CHECK(e!=NULL);CHECK(desk_open(image,&err)==NULL&&err==EBUSY);
 DeskStat st;CHECK(desk_stat(e,"/",&st)==0&&S_ISDIR(st.mode));CHECK(desk_mkdir(e,"/Folder")==0);CHECK(desk_mkdir(e,"/Folder/sub")==0);
 CHECK(desk_create(e,"/Folder/hello.txt")==0);CHECK(desk_create(e,"/Folder/hello.txt")==-1&&errno==EEXIST);
 const char data[]="Original Desk NTFS engine\n";CHECK(desk_write(e,"/Folder/hello.txt",data,sizeof(data)-1,0)==sizeof(data)-1);
 CHECK(desk_write(e,"/Folder/hello.txt","ABC",3,4096)==3);char buf[8192]={0};CHECK(desk_read(e,"/Folder/hello.txt",buf,sizeof(buf),0)==4099);CHECK(!memcmp(buf,data,sizeof(data)-1));CHECK(!memcmp(buf+4096,"ABC",3));CHECK(buf[1024]==0);
 CHECK(desk_stat(e,"/Folder/hello.txt",&st)==0&&st.size==4099);CHECK(desk_truncate(e,"/Folder/hello.txt",10)==0);CHECK(desk_stat(e,"/Folder/hello.txt",&st)==0&&st.size==10);
 CHECK(desk_create(e,"/Folder/日本語-é.txt")==0);CHECK(desk_write(e,"/Folder/日本語-é.txt",data,sizeof(data)-1,0)==sizeof(data)-1);
 CHECK(desk_stat(e,"/folder/HELLO.TXT",&st)==0);CHECK(desk_rename(e,"/Folder","/folder/sub/cycle")==-1&&errno==EINVAL);
 int count=0;CHECK(desk_list(e,"/Folder",entries,&count)==0&&count==3);CHECK(desk_list(e,"/Folder",cancel,NULL)==-1&&errno==ECANCELED);
 CHECK(desk_rename(e,"/Folder/hello.txt","/Folder/日本語-é.txt")==-1&&errno==EEXIST);CHECK(desk_rename(e,"/Folder/hello.txt","/Folder/moved.txt")==0);
 CHECK(desk_rename(e,"/Folder/sub","/RenamedDir")==0);CHECK(desk_stat(e,"/RenamedDir",&st)==0&&S_ISDIR(st.mode));CHECK(desk_stat(e,"/Folder/sub",&st)==-1&&errno==ENOENT);
 CHECK(desk_create(e,"/Folder/../escape")==-1&&errno==EINVAL);CHECK(desk_create(e,"/Folder/a:b")==-1&&errno==EINVAL);CHECK(desk_stat(e,"/$MFT",&st)==-1&&errno==EPERM);
 CHECK(desk_close(e)==0);
 e=desk_open_readonly(image,&err);CHECK(e!=NULL);CHECK(desk_stat(e,"/Folder/moved.txt",&st)==0&&st.size==10);CHECK(desk_create(e,"/deny")==-1&&errno==EROFS);CHECK(desk_write(e,"/Folder/moved.txt",data,1,0)==-1&&errno==EROFS);CHECK(desk_close(e)==0);
 e=desk_open(image,&err);CHECK(e!=NULL);CHECK(desk_unlink(e,"/Folder/moved.txt",0)==0);CHECK(desk_unlink(e,"/Folder/日本語-é.txt",0)==0);CHECK(desk_unlink(e,"/Folder",1)==0);CHECK(desk_unlink(e,"/RenamedDir",1)==0);CHECK(desk_create(e,"/Verified.txt")==0);CHECK(desk_write(e,"/Verified.txt",data,sizeof(data)-1,0)==sizeof(data)-1);CHECK(desk_close(e)==0);
 printf("PASS %d checks: real NTFS image %s\n",checks,image);return 0;}
