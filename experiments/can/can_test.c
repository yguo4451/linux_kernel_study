/*
 * can_test.c - SocketCAN 用户态测试工具（BusyBox 无 can-utils 时自备）
 *
 * 用法:
 *   can_test send <ifname> <canid> <hexdata>   发送一帧，如 can_test send can0 123 AABBCC
 *   can_test recv <ifname> <count>             收 N 帧后退出
 *   can_test both <ifname> <canid> <hexdata>   先发一帧再收一帧（验证回环）
 *
 * 编译（容器内静态编译）:
 *   gcc -static -O2 -o can_test can_test.c
 */
#include <errno.h>
#include <net/if.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <unistd.h>

#include <linux/can.h>
#include <linux/can/raw.h>

/* 打开并绑定一个 CAN_RAW 套接字到指定接口 */
static int open_can(const char *ifname)
{
	struct sockaddr_can addr;
	struct ifreq ifr;
	int s;

	s = socket(PF_CAN, SOCK_RAW, CAN_RAW);
	if (s < 0) {
		perror("socket(PF_CAN)");
		return -1;
	}

	memset(&ifr, 0, sizeof(ifr));
	strncpy(ifr.ifr_name, ifname, IFNAMSIZ - 1);
	if (ioctl(s, SIOCGIFINDEX, &ifr) < 0) {
		perror("ioctl(SIOCGIFINDEX)");
		close(s);
		return -1;
	}
	printf("interface %s -> ifindex %d\n", ifname, ifr.ifr_ifindex);

	memset(&addr, 0, sizeof(addr));
	addr.can_family = AF_CAN;
	addr.can_ifindex = ifr.ifr_ifindex;
	if (bind(s, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
		perror("bind(AF_CAN)");
		close(s);
		return -1;
	}

	int one = 1;
	setsockopt(s, SOL_CAN_RAW, CAN_RAW_RECV_OWN_MSGS, &one, sizeof(one));
	return s;
}

/* "AABBCC" -> {0xAA,0xBB,0xCC}，返回字节数 */
static int parse_hex(const char *str, unsigned char *out, int max)
{
	int n = 0;
	while (str[0] && str[1] && n < max) {
		char byte[3] = { str[0], str[1], 0 };
		out[n++] = (unsigned char)strtoul(byte, NULL, 16);
		str += 2;
	}
	return n;
}

static int do_send(int s, canid_t canid, const char *hex)
{
	struct can_frame frame;

	memset(&frame, 0, sizeof(frame));
	frame.can_id = canid;
	frame.len = parse_hex(hex, frame.data, CAN_MAX_DLEN);

	if (write(s, &frame, sizeof(frame)) != sizeof(frame)) {
		perror("write(can_frame)");
		return -1;
	}
	printf("[user  ] sent  id=0x%03X len=%u\n", frame.can_id, frame.len);
	return 0;
}

/* 收 count 帧，或超时（默认 1s 无帧）后返回已收到的数量 */
static int do_recv(int s, int count)
{
	struct timeval tv = { .tv_sec = 1, .tv_usec = 0 };
	int got = 0;

	setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

	while (got < count) {
		struct can_frame frame;
		ssize_t n = read(s, &frame, sizeof(frame));

		if (n < 0) {
			if (errno == EINTR)
				continue;
			if (errno == EAGAIN || errno == EWOULDBLOCK) {
				printf("[user  ] timeout, got %d frame(s)\n", got);
				break;
			}
			perror("read(can_frame)");
			return -1;
		}
		if (n != sizeof(frame)) {
			printf("[user  ] short read %zd\n", n);
			continue;
		}
		printf("[user  ] recv  id=0x%03X%s len=%u data=",
		       frame.can_id & CAN_EFF_MASK,
		       (frame.can_id & CAN_EFF_FLAG) ? "(ext)" : "", frame.len);
		for (int i = 0; i < frame.len; i++)
			printf("%02X", frame.data[i]);
		printf("\n");
		got++;
	}
	return 0;
}

int main(int argc, char **argv)
{
	if (argc < 3) {
		fprintf(stderr,
			"usage:\n"
			"  %s send <ifname> <canid> <hexdata>\n"
			"  %s recv <ifname> <count>\n"
			"  %s both <ifname> <canid> <hexdata>\n",
			argv[0], argv[0], argv[0]);
		return 1;
	}

	int s = open_can(argv[2]);
	if (s < 0)
		return 1;

	int ret = 0;
	if (!strcmp(argv[1], "send")) {
		if (argc < 5) { fprintf(stderr, "missing canid/hexdata\n"); return 1; }
		ret = do_send(s, strtoul(argv[3], NULL, 0), argv[4]);
	} else if (!strcmp(argv[1], "recv")) {
		ret = do_recv(s, (argc >= 4) ? atoi(argv[3]) : 1);
	} else if (!strcmp(argv[1], "both")) {
		if (argc < 5) { fprintf(stderr, "missing canid/hexdata\n"); return 1; }
		ret = do_send(s, strtoul(argv[3], NULL, 0), argv[4]);
		if (ret == 0)
			ret = do_recv(s, 4);   /* 可能收到多帧：软件回环 + 驱动模拟接收 */
	} else {
		fprintf(stderr, "unknown mode: %s\n", argv[1]);
		ret = 1;
	}

	close(s);
	return ret ? 1 : 0;
}
