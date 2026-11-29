/* Host-test stand-in for <sys/syscall.h>: the harness routes every
 * syscall() from drm_override.c to its fake kernel, so only the SYS_ioctl
 * name has to exist (some host C libraries ship no sys/syscall.h). */
#ifndef PGEN_TEST_SYS_SYSCALL_H
#define PGEN_TEST_SYS_SYSCALL_H
#ifndef SYS_ioctl
#define SYS_ioctl 54
#endif
#endif
