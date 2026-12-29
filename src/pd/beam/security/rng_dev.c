/* The RNG's virtual files (rng_dev.h). */
#include "rng_dev.h"
#include "rng.h"
#include "runtime_ctl_device.h"
#include "runtime_fd.h"
#include "runtime_restart.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>

static_assert(rng_max_request <= LONG_MAX, "a grant fits a syscall result");

long rng_dev_fill(void *buf, size_t len) {
  const rng_grant grant = rng_fill(buf, len);
  switch (grant.result) {
  case rng_ok:
    return (long)grant.granted;
  case rng_bad_buffer:
    return -EFAULT;
  case rng_not_seeded:
    return -EAGAIN;
  case rng_reseed_due:
    break;
  }
  return -EIO;
}

static ssize_t urandom_read(void *data, size_t count, int fd) {
  (void)fd;
  return rng_dev_fill(data, count);
}

/* io.c calls fstat without a null check, so every descriptor sets one. */
static int urandom_fstat(int fd, struct stat *st) {
  (void)fd;
  *st = (struct stat){.st_mode = S_IFCHR | 0444, .st_nlink = 1};
  return 0;
}

static int status_fstat(int fd, struct stat *st) {
  (void)fd;
  *st = (struct stat){.st_mode = S_IFCHR | 0444,
                      .st_nlink = 1,
                      .st_size = (off_t)sizeof(chryso_rng_status)};
  return 0;
}

static ssize_t status_read(void *data, size_t count, int fd) {
  fd_entry_t *e = posix_fd_entry(fd);
  if (e == nullptr || e->file_ptr < 0) {
    return -EBADF;
  }
  switch (runtime_stat_read_decide(count, (uint64_t)e->file_ptr,
                                   sizeof(chryso_rng_status))) {
  case runtime_stat_eof:
    return 0;
  case runtime_stat_short:
    return -EMSGSIZE;
  case runtime_stat_copy: {
    chryso_rng_status record = {};
    rng_observe(beam_restart_generation(), &record);
    memcpy(data, &record, sizeof record);
    e->file_ptr = (off_t)sizeof record;
    return (ssize_t)sizeof record;
  }
  }
  return -EIO;
}

typedef enum : uint8_t { file_none, file_random, file_status } rng_file;

static rng_file file_at(const char *path) {
  if (path == nullptr) {
    return file_none;
  }
  const char *name = path[0] == '/' ? path + 1 : path;
  if (strcmp(name, "dev/urandom") == 0 || strcmp(name, "dev/random") == 0) {
    return file_random;
  }
  return strcmp(name, "dev/chrysorng") == 0 ? file_status : file_none;
}

bool rng_dev_handles_path(const char *path) {
  return file_at(path) != file_none;
}

int rng_dev_open(const char *path, int flags) {
  if (file_at(path) == file_random) {
    return runtime_fd_alloc(urandom_read, nullptr, urandom_fstat, O_RDONLY);
  }
  if ((flags & O_ACCMODE) != O_RDONLY) {
    return -EACCES;
  }
  return runtime_fd_alloc(status_read, nullptr, status_fstat, O_RDONLY);
}
