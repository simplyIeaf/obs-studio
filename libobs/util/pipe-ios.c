#include "pipe.h"
#include <stdint.h>

os_process_pipe_t *os_process_pipe_create(const char *cmd_line, const char *type)
{
	UNUSED_PARAMETER(cmd_line);
	UNUSED_PARAMETER(type);
	return NULL;
}

os_process_pipe_t *os_process_pipe_create2(const os_process_args_t *args, const char *type)
{
	UNUSED_PARAMETER(args);
	UNUSED_PARAMETER(type);
	return NULL;
}

int os_process_pipe_destroy(os_process_pipe_t *pp)
{
	UNUSED_PARAMETER(pp);
	return 0;
}

size_t os_process_pipe_read(os_process_pipe_t *pp, uint8_t *data, size_t len)
{
	UNUSED_PARAMETER(pp);
	UNUSED_PARAMETER(data);
	UNUSED_PARAMETER(len);
	return 0;
}

size_t os_process_pipe_read_err(os_process_pipe_t *pp, uint8_t *data, size_t len)
{
	UNUSED_PARAMETER(pp);
	UNUSED_PARAMETER(data);
	UNUSED_PARAMETER(len);
	return 0;
}

size_t os_process_pipe_write(os_process_pipe_t *pp, const uint8_t *data, size_t len)
{
	UNUSED_PARAMETER(pp);
	UNUSED_PARAMETER(data);
	UNUSED_PARAMETER(len);
	return 0;
}
