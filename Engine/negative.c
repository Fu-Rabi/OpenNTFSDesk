#include "config.h"
#include "DeskEngine.h"
#include <stdio.h>
#include <errno.h>
#include <string.h>
#include <unistd.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include "ntfs-3g/volume.h"
#include "ntfs-3g/device.h"
#include "ntfs-3g/dir.h"
#include "ntfs-3g/inode.h"
int main(int argc,char **argv){struct stat st;if(argc!=3||lstat(argv[2],&st)||!S_ISREG(st.st_mode))return 2;
 int error=0;if(!strcmp(argv[1],"probe")){DeskEngine *e=desk_open(argv[2],&error);if(e){desk_close(e);return 20;}return (error==EAGAIN||error==EACCES)?0:21;}
 if(!strcmp(argv[1],"locking")){DeskEngine *e=desk_open(argv[2],&error);if(!e)return 22;pid_t p=fork();if(p<0)return 23;if(!p){execl(argv[0],argv[0],"probe",argv[2],(char*)NULL);_exit(24);}int status;if(waitpid(p,&status,0)!=p||!WIFEXITED(status)||WEXITSTATUS(status))return 25;if(desk_close(e))return 26;puts("PASS exclusive whole-session lock across exec processes");return 0;}
 if(!strcmp(argv[1],"dirty")){ntfs_volume *v=ntfs_mount(argv[2],NTFS_MNT_FORENSIC);if(!v)return 3;if(ntfs_volume_write_flags(v,v->flags|VOLUME_IS_DIRTY))return 4;if(ntfs_umount(v,FALSE))return 5;}
 else if(!strcmp(argv[1],"hibernate")){DeskEngine *e=desk_open(argv[2],&error);if(!e)return 6;char data[4096]={0};memcpy(data,"hibr",4);if(desk_create(e,"/hiberfil.sys")||desk_write(e,"/hiberfil.sys",data,sizeof(data),0)!=sizeof(data)||desk_close(e))return 7;}
 else if(!strcmp(argv[1],"readonly")){ntfs_volume *v=ntfs_mount(argv[2],NTFS_MNT_FORENSIC);if(!v)return 30;ntfs_inode *ni=ntfs_pathname_to_inode(v,NULL,"/Verified.txt");if(!ni)return 31;ni->flags|=FILE_ATTR_READONLY;NInoSetDirty(ni);if(ntfs_inode_close(ni)||ntfs_umount(v,FALSE))return 32;DeskEngine *e=desk_open(argv[2],&error);if(!e)return 33;
 if(desk_write(e,"/Verified.txt","X",1,0)!=-1||errno!=EACCES)return 34;
 if(desk_truncate(e,"/Verified.txt",0)!=-1||errno!=EACCES)return 35;
 if(desk_unlink(e,"/Verified.txt",0)!=-1||errno!=EACCES)return 36;
 if(desk_rename(e,"/Verified.txt","/renamed")!=-1||errno!=EACCES)return 37;
 if(desk_create(e,"/staging")||desk_rename(e,"/staging","/Verified.txt")!=-1||errno!=EEXIST)return 38;
 if(desk_close(e))return 39;puts("PASS read-only file write/truncate/unlink/rename and replacement refusal");return 0;}
 else return 2;
 DeskEngine *denied=desk_open(argv[2],&error);if(denied){desk_close(denied);return 8;}printf("PASS %s rejected errno=%d (%s)\n",argv[1],error,strerror(error));return 0;}
