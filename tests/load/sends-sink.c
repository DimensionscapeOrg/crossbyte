#define _GNU_SOURCE
/*
	The far end of scenario F (tests/load/SendFanout.hx) on Linux: accepts
	every connection on the port and reads what arrives, as fast as it
	comes, and keeps none of it. Once a second it says how many are open
	and what arrived. A connection that has sent something and then nothing
	for a second it closes, so the sender's ports are not the ones left
	waiting out TIME_WAIT: a run of 1,600 connections a few times a minute
	would use up the machine's ephemeral ports otherwise.

		gcc -O2 -o sends-sink tests/load/sends-sink.c
		./sends-sink 7400
*/
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

int main(int argc, char **argv) {
	int port = argc > 1 ? atoi(argv[1]) : 7400;
	int listener = socket(AF_INET, SOCK_STREAM | SOCK_NONBLOCK, 0);
	int one = 1;
	setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
	struct sockaddr_in at;
	memset(&at, 0, sizeof at);
	at.sin_family = AF_INET;
	at.sin_port = htons(port);
	at.sin_addr.s_addr = htonl(INADDR_ANY);
	if (bind(listener, (struct sockaddr *)&at, sizeof at) != 0 || listen(listener, 4096) != 0) {
		perror("sends-sink");
		return 1;
	}
	int poll = epoll_create1(0);
	struct epoll_event event = {.events = EPOLLIN, .data.fd = listener};
	epoll_ctl(poll, EPOLL_CTL_ADD, listener, &event);

	static char buffer[1 << 16];
	static time_t heard[65536];
	struct epoll_event ready[1024];
	long long received = 0;
	int open = 0;
	time_t last = time(NULL);
	printf("sends-sink: listening on port %d\n", port);
	fflush(stdout);
	for (;;) {
		int n = epoll_wait(poll, ready, 1024, 1000);
		for (int i = 0; i < n; i++) {
			int fd = ready[i].data.fd;
			if (fd == listener) {
				int peer;
				while ((peer = accept4(listener, NULL, NULL, SOCK_NONBLOCK)) >= 0) {
					struct epoll_event e = {.events = EPOLLIN, .data.fd = peer};
					epoll_ctl(poll, EPOLL_CTL_ADD, peer, &e);
					open++;
				}
				continue;
			}
			for (;;) {
				ssize_t got = recv(fd, buffer, sizeof buffer, 0);
				if (got > 0) {
					received += got;
					if (fd < 65536) {
						heard[fd] = time(NULL);
					}
					continue;
				}
				if (got == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
					epoll_ctl(poll, EPOLL_CTL_DEL, fd, NULL);
					close(fd);
					if (fd < 65536) {
						heard[fd] = 0;
					}
					open--;
				}
				break;
			}
		}
		time_t now = time(NULL);
		if (now != last) {
			for (int fd = 0; fd < 65536; fd++) {
				if (heard[fd] != 0 && now - heard[fd] > 1) {
					epoll_ctl(poll, EPOLL_CTL_DEL, fd, NULL);
					close(fd);
					heard[fd] = 0;
					open--;
				}
			}
			printf("sends-sink: %d open, %lld KB/s\n", open, received / 1000 / (long long)(now - last));
			fflush(stdout);
			received = 0;
			last = now;
		}
	}
}
