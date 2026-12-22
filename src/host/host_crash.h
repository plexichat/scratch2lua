#ifndef HOST_CRASH_H
#define HOST_CRASH_H

void host_crash_note_frame(long frame);
void host_crash_install(void);
void host_crash_set_log_path(const char *path);

#endif
