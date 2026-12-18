#ifndef CBACKUPARCHIVE_H
#define CBACKUPARCHIVE_H

#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>
#include <zlib.h>

struct archive;
struct archive_entry;

struct archive *archive_read_new(void);
int archive_read_support_format_tar(struct archive *);
int archive_read_open_fd(struct archive *, int, size_t);
int archive_read_open(struct archive *, void *, int (*)(struct archive *, void *),
                      ssize_t (*)(struct archive *, void *, const void **),
                      int (*)(struct archive *, void *));
int archive_read_next_header(struct archive *, struct archive_entry **);
ssize_t archive_read_data(struct archive *, void *, size_t);
int archive_read_data_skip(struct archive *);
int archive_read_free(struct archive *);
int64_t archive_filter_bytes(struct archive *, int);
const char *archive_entry_pathname(struct archive_entry *);
const char *archive_entry_hardlink(struct archive_entry *);
const char *archive_entry_symlink(struct archive_entry *);
mode_t archive_entry_filetype(struct archive_entry *);
int64_t archive_entry_size(struct archive_entry *);

int32_t macha_casefold(const uint16_t *input, int32_t input_size, uint16_t *output, int32_t output_size);
uint8_t macha_combining_class(uint32_t scalar);

#endif
