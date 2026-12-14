// port/sdk/runtime (macOS host): the environment, folders and files port_config.c asks about (config_host.h).
#include "config_host.h"

#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <unistd.h>


const char *port_config_host_getenv(const char *name)
{
    return getenv(name);
}

int port_config_host_setenv(const char *name, const char *value)
{
    return setenv(name, value, 1) == 0;
}

int port_config_host_config_directory(char *path, unsigned long size)
{
    const char *home = getenv("HOME");
    int written = home ? snprintf(path, size, "%s/Library/Application Support/Halo3", home) : -1;
    return written > 0 && (unsigned long)written < size;
}

int port_config_host_current_directory(char *path, unsigned long size)
{
    return getcwd(path, size) != 0;
}

int port_config_host_display(void)
{
    return 1;
}


int port_config_host_file_exists(const char *path)
{
    struct stat info;
    return stat(path, &info) == 0 && S_ISREG(info.st_mode);
}

int port_config_host_absolute(const char *path)
{
    return path[0] == '/';
}
