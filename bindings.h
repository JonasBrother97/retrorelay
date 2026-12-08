#define _GNU_SOURCE 1
#include <microhttpd.h>
#include <curl/curl.h>
#include <archive.h>
#include <archive_entry.h>
#include <sqlite3.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <pthread.h>
#include <sys/file.h>
#include <dirent.h>
#include <netinet/in.h>
#include <arpa/inet.h>
