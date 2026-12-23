// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * xpad-gip-wake: Userspace wake helper for Xbox One / Series X|S (GIP)
 * controllers on kernels using the in-tree `xpad` driver (e.g. CachyOS EAC
 * with module.sig_enforce=1 where out-of-tree `xone` cannot be loaded).
 *
 * Why this exists:
 *   In-tree `xpad` only sends the GIP startup handshake (`xboxone_power_on`,
 *   `xboxone_led_on`, `xboxone_auth_done`) inside `xpad_open()` on the 0 -> 1
 *   open transition, and ignores later `GIP_CMD_ANNOUNCE` packets for
 *   controllers like Xbox Series X|S (045e:0b12). If the controller is already
 *   plugged in and turned on later, it blinks without locking onto USB until
 *   unplugged and replugged.
 *
 * How it works with near-zero overhead:
 *   1. Discovers GIP interfaces (class ff, subclass 47, protocol d0, intf 00)
 *      bound to `/sys/bus/usb/drivers/xpad`.
 *   2. Holds each controller's `/dev/input/eventN` open read-only (no grab) so
 *      `xpad` keeps polling the interrupt-IN endpoint and so we can observe
 *      whether real input events are flowing.
 *   3. Polls `/sys/bus/usb/devices/<dev>/urbnum` every 200 ms. `/dev/usbmon*`
 *      stays CLOSED during normal idle, M&K gaming, and controller gaming.
 *   4. Only when `urbnum` increments without accompanying evdev input (and
 *      not already verified as periodic `GIP_CMD_STATUS`) does it briefly open
 *      `/dev/usbmon<bus>` (up to 1.6 s) to confirm a `GIP_CMD_ANNOUNCE`
 *      (`0x02 0x20`) packet on the controller's interrupt-IN endpoint.
 *   5. On confirmed `GIP_CMD_ANNOUNCE`, closes `usbmon`, unbinds/rebinds
 *      `xpad` on that interface (escalating to `USBDEVFS_RESET` if a second
 *      announce occurs immediately after), and reopens the new evdev node so
 *      `xpad_open()` immediately runs `xpad_start_xbox_one()`.
 */

#define _GNU_SOURCE

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <linux/usbdevice_fs.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

/* Linux usbmon binary ABI (drivers/usb/mon/mon_bin.c) */
#define MON_IOC_MAGIC       0x92
#define MON_IOCT_RING_SIZE  _IO(MON_IOC_MAGIC, 4)
#define MON_IOCX_GETX       _IOW(MON_IOC_MAGIC, 10, struct mon_bin_get)

#define USBMON_PIPE_INTERRUPT 1
#define USBMON_RING_BYTES     (256u * 1024u)

struct mon_bin_hdr {
	uint64_t id;
	unsigned char type;
	unsigned char xfer_type;
	unsigned char epnum;
	unsigned char devnum;
	uint16_t busnum;
	char flag_setup;
	char flag_data;
	int64_t ts_sec;
	int32_t ts_usec;
	int32_t status;
	uint32_t len_urb;
	uint32_t len_cap;
	union {
		unsigned char setup[8];
		struct {
			int32_t error_count;
			int32_t numdesc;
		} iso;
	} s;
	int32_t interval;
	int32_t start_frame;
	uint32_t xfer_flags;
	uint32_t ndesc;
};

_Static_assert(sizeof(struct mon_bin_hdr) == 64, "mon_bin_hdr must be 64 bytes");

struct mon_bin_get {
	struct mon_bin_hdr *hdr;
	void *data;
	size_t alloc;
};

/* Microsoft Game Input Protocol (GIP) packet headers */
#define GIP_CMD_ANNOUNCE     0x02
#define GIP_CMD_STATUS       0x03
#define GIP_CMD_VIRTUAL_KEY  0x07
#define GIP_CMD_INPUT        0x20
#define GIP_OPT_INTERNAL     0x20

/* Timing & limits */
#define MAX_DEVICES              8
#define POLL_INTERVAL_MS         200
#define RESCAN_INTERVAL_MS       1000
#define IDLE_OFF_MS              4000
#define INPUT_SUPPRESS_MS        600
#define REBIND_COOLDOWN_MS       4000
#define REBIND_ESCALATE_WINDOW   15000
#define REBIND_BACKOFF_MS        10000
#define PEEK_TIMEOUT_MS          2200
#define PEEK_RETRY_COOLDOWN_MS   2000

#define XPAD_DRIVER_DIR  "/sys/bus/usb/drivers/xpad"
#define USB_DEVICES_DIR  "/sys/bus/usb/devices"

struct gip_dev {
	bool active;
	char intf_name[64];     /* e.g. "1-7.1:1.0" */
	char dev_name[64];      /* e.g. "1-7.1" */
	char ev_path[64];       /* e.g. "/dev/input/event10" */
	int busnum;
	int devnum;
	unsigned char ep_in;    /* e.g. 0x82 */
	int ev_fd;

	uint64_t last_urbnum;
	bool urbnum_valid;
	int64_t urb_last_change_ms;
	int64_t last_input_ms;
	int64_t last_rebind_ms;
	int64_t last_peek_ms;
	int64_t backoff_until_ms;
	int consecutive_rebinds;

	bool controller_awake;  /* USB traffic seen within IDLE_OFF_MS */
	bool status_verified;   /* Confirmed ON via GIP_CMD_STATUS or real input */
};

enum peek_result {
	PEEK_ERROR = -1,
	PEEK_NONE = 0,
	PEEK_ANNOUNCE = 1,
	PEEK_STATUS = 2,
	PEEK_INPUT = 3,
};

static volatile sig_atomic_t g_stop = 0;
static bool g_verbose = false;
static bool g_warned_usbmon = false;

static void handle_signal(int sig)
{
	(void)sig;
	g_stop = 1;
}

static int64_t now_ms(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

static void sleep_ms(int ms)
{
	struct timespec req = {
		.tv_sec = ms / 1000,
		.tv_nsec = (long)(ms % 1000) * 1000000L,
	};
	while (!g_stop && nanosleep(&req, &req) == -1 && errno == EINTR) {
	}
}

static bool read_sysfs_str(const char *path, char *buf, size_t len)
{
	int fd = open(path, O_RDONLY | O_CLOEXEC);
	if (fd < 0)
		return false;

	ssize_t n = read(fd, buf, len - 1);
	close(fd);
	if (n <= 0)
		return false;

	buf[n] = '\0';
	while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r' || buf[n - 1] == ' '))
		buf[--n] = '\0';
	return true;
}

static bool read_sysfs_u64(const char *path, uint64_t *out)
{
	char buf[64];
	if (!read_sysfs_str(path, buf, sizeof(buf)))
		return false;

	char *end = NULL;
	errno = 0;
	unsigned long long v = strtoull(buf, &end, 0);
	if (errno != 0 || end == buf || *end != '\0')
		return false;

	*out = (uint64_t)v;
	return true;
}

static bool read_sysfs_hex(const char *path, unsigned int *out)
{
	char buf[32];
	if (!read_sysfs_str(path, buf, sizeof(buf)))
		return false;

	char *end = NULL;
	errno = 0;
	unsigned long v = strtoul(buf, &end, 16);
	if (errno != 0 || end == buf || *end != '\0')
		return false;

	*out = (unsigned int)v;
	return true;
}

static bool write_sysfs_str(const char *path, const char *val)
{
	int fd = open(path, O_WRONLY | O_CLOEXEC);
	if (fd < 0)
		return false;

	size_t len = strlen(val);
	ssize_t n = write(fd, val, len);
	int saved = errno;
	close(fd);
	errno = saved;
	return n == (ssize_t)len;
}

static bool is_gip_data_interface(const char *intf_name)
{
	char path[512];
	char val[32];

	if (snprintf(path, sizeof(path), USB_DEVICES_DIR "/%s/bInterfaceClass", intf_name) >= (int)sizeof(path))
		return false;
	if (!read_sysfs_str(path, val, sizeof(val)) || strcasecmp(val, "ff") != 0)
		return false;

	if (snprintf(path, sizeof(path), USB_DEVICES_DIR "/%s/bInterfaceSubClass", intf_name) >= (int)sizeof(path))
		return false;
	if (!read_sysfs_str(path, val, sizeof(val)) || strcasecmp(val, "47") != 0)
		return false;

	if (snprintf(path, sizeof(path), USB_DEVICES_DIR "/%s/bInterfaceProtocol", intf_name) >= (int)sizeof(path))
		return false;
	if (!read_sysfs_str(path, val, sizeof(val)) || strcasecmp(val, "d0") != 0)
		return false;

	if (snprintf(path, sizeof(path), USB_DEVICES_DIR "/%s/bInterfaceNumber", intf_name) >= (int)sizeof(path))
		return false;
	if (!read_sysfs_str(path, val, sizeof(val)) || strcasecmp(val, "00") != 0)
		return false;

	return true;
}

static unsigned char find_interrupt_in_ep(const char *intf_name)
{
	char dir_path[256];
	if (snprintf(dir_path, sizeof(dir_path), USB_DEVICES_DIR "/%s", intf_name) >= (int)sizeof(dir_path))
		return 0;

	DIR *d = opendir(dir_path);
	if (!d)
		return 0;

	unsigned char result = 0;
	struct dirent *ent;
	while ((ent = readdir(d)) != NULL) {
		if (strncmp(ent->d_name, "ep_", 3) != 0)
			continue;

		char p_addr[600], p_attr[600];
		unsigned int addr = 0, attr = 0;
		if (snprintf(p_addr, sizeof(p_addr), "%s/%s/bEndpointAddress", dir_path, ent->d_name) >= (int)sizeof(p_addr))
			continue;
		if (snprintf(p_attr, sizeof(p_attr), "%s/%s/bmAttributes", dir_path, ent->d_name) >= (int)sizeof(p_attr))
			continue;

		if (read_sysfs_hex(p_addr, &addr) && read_sysfs_hex(p_attr, &attr)) {
			if ((addr & 0x80u) != 0 && (attr & 0x03u) == 0x03u) {
				result = (unsigned char)(addr & 0xffu);
				break;
			}
		}
	}

	closedir(d);
	return result;
}

static bool find_evdev_path(const char *intf_name, char *out, size_t out_len)
{
	char input_dir[256];
	if (snprintf(input_dir, sizeof(input_dir), USB_DEVICES_DIR "/%s/input", intf_name) >= (int)sizeof(input_dir))
		return false;

	DIR *d = opendir(input_dir);
	if (!d)
		return false;

	bool found = false;
	struct dirent *ent;
	while (!found && (ent = readdir(d)) != NULL) {
		if (strncmp(ent->d_name, "input", 5) != 0)
			continue;

		char sub_dir[600];
		if (snprintf(sub_dir, sizeof(sub_dir), "%s/%s", input_dir, ent->d_name) >= (int)sizeof(sub_dir))
			continue;
		DIR *sd = opendir(sub_dir);
		if (!sd)
			continue;

		struct dirent *sent;
		while ((sent = readdir(sd)) != NULL) {
			if (strncmp(sent->d_name, "event", 5) == 0) {
				int n = snprintf(out, out_len, "/dev/input/%s", sent->d_name);
				if (n > 0 && (size_t)n < out_len) {
					found = true;
					break;
				}
			}
		}
		closedir(sd);
	}

	closedir(d);
	return found;
}

static void close_dev(struct gip_dev *dev)
{
	if (dev->ev_fd >= 0) {
		close(dev->ev_fd);
		dev->ev_fd = -1;
	}
	dev->active = false;
}

static bool open_dev_evdev(struct gip_dev *dev)
{
	if (dev->ev_fd >= 0) {
		close(dev->ev_fd);
		dev->ev_fd = -1;
	}

	if (!find_evdev_path(dev->intf_name, dev->ev_path, sizeof(dev->ev_path)))
		return false;

	dev->ev_fd = open(dev->ev_path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
	return dev->ev_fd >= 0;
}

static bool read_dev_bus_devnum(const char *dev_name, int *busnum, int *devnum)
{
	char p_bus[256], p_dev[256];
	uint64_t b = 0, d = 0;

	snprintf(p_bus, sizeof(p_bus), USB_DEVICES_DIR "/%s/busnum", dev_name);
	snprintf(p_dev, sizeof(p_dev), USB_DEVICES_DIR "/%s/devnum", dev_name);
	if (!read_sysfs_u64(p_bus, &b) || !read_sysfs_u64(p_dev, &d))
		return false;

	*busnum = (int)b;
	*devnum = (int)d;
	return true;
}

static bool read_dev_urbnum(const struct gip_dev *dev, uint64_t *out)
{
	char path[256];
	snprintf(path, sizeof(path), USB_DEVICES_DIR "/%s/urbnum", dev->dev_name);
	return read_sysfs_u64(path, out);
}

/*
 * Drain pending evdev events without blocking.
 * Returns:
 *   1 if any non-SYN input event was read,
 *   0 if no non-SYN input event was pending,
 *  -1 if the evdev fd errored (e.g. ENODEV on disconnect).
 */
static int drain_evdev(struct gip_dev *dev)
{
	if (dev->ev_fd < 0)
		return -1;

	struct input_event evs[32];
	bool saw_input = false;

	for (;;) {
		ssize_t n = read(dev->ev_fd, evs, sizeof(evs));
		if (n < 0) {
			if (errno == EAGAIN || errno == EWOULDBLOCK)
				break;
			if (errno == EINTR)
				continue;
			return -1;
		}
		if (n == 0)
			return -1;

		size_t count = (size_t)n / sizeof(struct input_event);
		for (size_t i = 0; i < count; i++) {
			if (evs[i].type != EV_SYN)
				saw_input = true;
		}
	}

	return saw_input ? 1 : 0;
}

static enum peek_result peek_usbmon_for_announce(struct gip_dev *dev)
{
	char mon_path[64];
	snprintf(mon_path, sizeof(mon_path), "/dev/usbmon%d", dev->busnum);

	int mon_fd = open(mon_path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
	if (mon_fd < 0) {
		if (!g_warned_usbmon) {
			fprintf(stderr, "xpad-gip-wake: failed to open %s: %s (is usbmon loaded?)\n",
			        mon_path, strerror(errno));
			g_warned_usbmon = true;
		}
		return PEEK_ERROR;
	}
	g_warned_usbmon = false;

	/* Best-effort ring sizing so busy sibling devices (high-Hz mice) don't wrap */
	(void)ioctl(mon_fd, MON_IOCT_RING_SIZE, USBMON_RING_BYTES);

	int64_t deadline = now_ms() + PEEK_TIMEOUT_MS;
	enum peek_result result = PEEK_NONE;

	while (!g_stop && result == PEEK_NONE) {
		int64_t rem = deadline - now_ms();
		if (rem <= 0)
			break;

		struct pollfd pfds[2];
		nfds_t nfds = 1;
		pfds[0].fd = mon_fd;
		pfds[0].events = POLLIN;
		if (dev->ev_fd >= 0) {
			pfds[1].fd = dev->ev_fd;
			pfds[1].events = POLLIN;
			nfds = 2;
		}

		int prc = poll(pfds, nfds, (int)rem);
		if (prc < 0) {
			if (errno == EINTR)
				continue;
			break;
		}
		if (prc == 0)
			break;

		if (nfds == 2 && (pfds[1].revents & (POLLIN | POLLERR | POLLHUP))) {
			int drc = drain_evdev(dev);
			if (drc < 0) {
				result = PEEK_ERROR;
				break;
			}
			if (drc > 0) {
				result = PEEK_INPUT;
				break;
			}
		}

		if (pfds[0].revents & POLLIN) {
			for (;;) {
				struct mon_bin_hdr hdr;
				unsigned char data[64];
				struct mon_bin_get getb = {
					.hdr = &hdr,
					.data = data,
					.alloc = sizeof(data),
				};

				if (ioctl(mon_fd, MON_IOCX_GETX, &getb) < 0) {
					if (errno == EAGAIN || errno == ENODATA)
						break;
					if (errno == EINTR)
						continue;
					result = PEEK_ERROR;
					break;
				}

				if (hdr.type != 'C' ||
				    hdr.xfer_type != USBMON_PIPE_INTERRUPT ||
				    hdr.devnum != dev->devnum ||
				    hdr.epnum != dev->ep_in ||
				    hdr.status != 0 ||
				    hdr.len_cap < 2)
					continue;

				if (g_verbose) {
					fprintf(stderr, "xpad-gip-wake: %s pkt cmd=0x%02x opt=0x%02x len=%u\n",
					        dev->intf_name, data[0], data[1], hdr.len_cap);
				}

				if (data[0] == GIP_CMD_ANNOUNCE && (data[1] & GIP_OPT_INTERNAL)) {
					result = PEEK_ANNOUNCE;
					break;
				}
				if (data[0] == GIP_CMD_STATUS && (data[1] & GIP_OPT_INTERNAL)) {
					result = PEEK_STATUS;
					break;
				}
				if (data[0] == GIP_CMD_INPUT || data[0] == GIP_CMD_VIRTUAL_KEY) {
					result = PEEK_INPUT;
					break;
				}
			}
		}
	}

	close(mon_fd);
	return result;
}

static bool usb_reset_device_node(int busnum, int devnum)
{
	char usb_path[64];
	snprintf(usb_path, sizeof(usb_path), "/dev/bus/usb/%03d/%03d", busnum, devnum);

	int fd = open(usb_path, O_WRONLY | O_CLOEXEC);
	if (fd < 0)
		return false;

	int rc = ioctl(fd, USBDEVFS_RESET, 0);
	int saved = errno;
	close(fd);
	errno = saved;
	return rc == 0;
}

static void rebind_device(struct gip_dev *dev)
{
	int64_t t = now_ms();

	if (dev->last_rebind_ms > 0 && t - dev->last_rebind_ms < REBIND_ESCALATE_WINDOW) {
		dev->consecutive_rebinds++;
	} else {
		dev->consecutive_rebinds = 1;
	}

	if (dev->consecutive_rebinds > 3) {
		fprintf(stderr, "xpad-gip-wake: %s backing off %d ms after rapid rebinds\n",
		        dev->intf_name, REBIND_BACKOFF_MS);
		dev->backoff_until_ms = t + REBIND_BACKOFF_MS;
		dev->consecutive_rebinds = 0;
		return;
	}

	if (dev->ev_fd >= 0) {
		close(dev->ev_fd);
		dev->ev_fd = -1;
	}

	if (dev->consecutive_rebinds == 1) {
		fprintf(stderr, "xpad-gip-wake: %s GIP announce detected -> rebinding xpad\n",
		        dev->intf_name);
		if (!write_sysfs_str(XPAD_DRIVER_DIR "/unbind", dev->intf_name)) {
			fprintf(stderr, "xpad-gip-wake: unbind %s failed: %s\n",
			        dev->intf_name, strerror(errno));
		}
		sleep_ms(150);
		if (!write_sysfs_str(XPAD_DRIVER_DIR "/bind", dev->intf_name)) {
			fprintf(stderr, "xpad-gip-wake: bind %s failed: %s\n",
			        dev->intf_name, strerror(errno));
		}
	} else {
		fprintf(stderr, "xpad-gip-wake: %s repeating GIP announce -> USBDEVFS_RESET %03d/%03d\n",
		        dev->intf_name, dev->busnum, dev->devnum);
		if (!usb_reset_device_node(dev->busnum, dev->devnum)) {
			fprintf(stderr, "xpad-gip-wake: USBDEVFS_RESET %03d/%03d failed: %s\n",
			        dev->busnum, dev->devnum, strerror(errno));
		}
		sleep_ms(250);
	}

	/* Wait for the recreated evdev node and open it to trigger xpad_open() */
	int64_t wait_until = now_ms() + 2000;
	while (!g_stop && now_ms() < wait_until) {
		if (open_dev_evdev(dev)) {
			fprintf(stderr, "xpad-gip-wake: %s reopened %s (xpad_open triggered)\n",
			        dev->intf_name, dev->ev_path);
			break;
		}
		sleep_ms(50);
	}

	/* Refresh busnum/devnum and urbnum after rebind/reset */
	(void)read_dev_bus_devnum(dev->dev_name, &dev->busnum, &dev->devnum);
	uint64_t u = 0;
	if (read_dev_urbnum(dev, &u)) {
		dev->last_urbnum = u;
		dev->urbnum_valid = true;
	}
	dev->last_rebind_ms = now_ms();
	dev->urb_last_change_ms = dev->last_rebind_ms;
	dev->controller_awake = true;
	dev->status_verified = false;
}

static struct gip_dev *find_tracked(struct gip_dev devs[MAX_DEVICES], const char *intf_name)
{
	for (int i = 0; i < MAX_DEVICES; i++) {
		if (devs[i].active && strcmp(devs[i].intf_name, intf_name) == 0)
			return &devs[i];
	}
	return NULL;
}

static void scan_devices(struct gip_dev devs[MAX_DEVICES])
{
	bool seen[MAX_DEVICES] = {false};

	DIR *d = opendir(XPAD_DRIVER_DIR);
	if (d) {
		struct dirent *ent;
		while ((ent = readdir(d)) != NULL) {
			const char *colon = strchr(ent->d_name, ':');
			if (!colon)
				continue;
			if (!is_gip_data_interface(ent->d_name))
				continue;

			struct gip_dev *existing = find_tracked(devs, ent->d_name);
			if (existing) {
				int idx = (int)(existing - devs);
				seen[idx] = true;

				int b = 0, dn = 0;
				if (read_dev_bus_devnum(existing->dev_name, &b, &dn) &&
				    (b != existing->busnum || dn != existing->devnum)) {
					existing->busnum = b;
					existing->devnum = dn;
					(void)open_dev_evdev(existing);
				} else if (existing->ev_fd < 0) {
					(void)open_dev_evdev(existing);
				}
				continue;
			}

			int slot = -1;
			for (int i = 0; i < MAX_DEVICES; i++) {
				if (!devs[i].active) {
					slot = i;
					break;
				}
			}
			if (slot < 0)
				continue;

			struct gip_dev *dev = &devs[slot];
			memset(dev, 0, sizeof(*dev));
			dev->ev_fd = -1;

			if (snprintf(dev->intf_name, sizeof(dev->intf_name), "%s", ent->d_name) >= (int)sizeof(dev->intf_name))
				continue;
			size_t dev_len = (size_t)(colon - ent->d_name);
			if (dev_len >= sizeof(dev->dev_name))
				dev_len = sizeof(dev->dev_name) - 1;
			memcpy(dev->dev_name, ent->d_name, dev_len);
			dev->dev_name[dev_len] = '\0';

			if (!read_dev_bus_devnum(dev->dev_name, &dev->busnum, &dev->devnum))
				continue;

			dev->ep_in = find_interrupt_in_ep(dev->intf_name);
			if (dev->ep_in == 0)
				continue;

			if (!open_dev_evdev(dev))
				continue;

			int64_t t = now_ms();
			dev->active = true;
			seen[slot] = true;
			dev->urb_last_change_ms = t;
			dev->last_input_ms = 0;
			dev->last_rebind_ms = t; /* Ignore initial xpad_open traffic */
			if (read_dev_urbnum(dev, &dev->last_urbnum))
				dev->urbnum_valid = true;

			fprintf(stderr,
			        "xpad-gip-wake: tracking %s (bus %d dev %d ep 0x%02x evdev %s)\n",
			        dev->intf_name, dev->busnum, dev->devnum, dev->ep_in, dev->ev_path);
		}
		closedir(d);
	}

	for (int i = 0; i < MAX_DEVICES; i++) {
		if (devs[i].active && !seen[i]) {
			fprintf(stderr, "xpad-gip-wake: untracking %s\n", devs[i].intf_name);
			close_dev(&devs[i]);
		}
	}
}

int main(int argc, char **argv)
{
	for (int i = 1; i < argc; i++) {
		if (strcmp(argv[i], "-v") == 0 || strcmp(argv[i], "--verbose") == 0)
			g_verbose = true;
	}

	setvbuf(stderr, NULL, _IOLBF, 0);

	struct sigaction sa = {0};
	sa.sa_handler = handle_signal;
	sigaction(SIGTERM, &sa, NULL);
	sigaction(SIGINT, &sa, NULL);

	struct gip_dev devs[MAX_DEVICES];
	for (int i = 0; i < MAX_DEVICES; i++) {
		memset(&devs[i], 0, sizeof(devs[i]));
		devs[i].ev_fd = -1;
	}

	int64_t last_scan_ms = 0;
	fprintf(stderr, "xpad-gip-wake: started\n");

	while (!g_stop) {
		int64_t t = now_ms();

		if (t - last_scan_ms >= RESCAN_INTERVAL_MS) {
			scan_devices(devs);
			last_scan_ms = t;
		}

		for (int i = 0; i < MAX_DEVICES && !g_stop; i++) {
			struct gip_dev *dev = &devs[i];
			if (!dev->active)
				continue;

			int drc = drain_evdev(dev);
			if (drc < 0) {
				fprintf(stderr, "xpad-gip-wake: %s evdev closed/removed\n",
				        dev->intf_name);
				close_dev(dev);
				last_scan_ms = 0;
				continue;
			}
			if (drc > 0) {
				dev->last_input_ms = t;
				dev->controller_awake = true;
				dev->status_verified = false;
			}

			uint64_t cur_urb = 0;
			if (!read_dev_urbnum(dev, &cur_urb)) {
				close_dev(dev);
				last_scan_ms = 0;
				continue;
			}

			if (!dev->urbnum_valid) {
				dev->last_urbnum = cur_urb;
				dev->urbnum_valid = true;
				dev->urb_last_change_ms = t;
				continue;
			}

			if (cur_urb == dev->last_urbnum) {
				if (t - dev->urb_last_change_ms >= IDLE_OFF_MS) {
					if (g_verbose && dev->controller_awake) {
						fprintf(stderr, "xpad-gip-wake: %s now USB-idle\n",
						        dev->intf_name);
					}
					dev->controller_awake = false;
					dev->status_verified = false;
				}
				continue;
			}

			/* urbnum changed */
			dev->last_urbnum = cur_urb;
			dev->urb_last_change_ms = t;

			/* Real evdev input just happened -> controller is working normally */
			if (t - dev->last_input_ms < INPUT_SUPPRESS_MS) {
				dev->controller_awake = true;
				continue;
			}

			/* Ignore traffic right after our own rebind/initial open or during backoff */
			if (t - dev->last_rebind_ms < REBIND_COOLDOWN_MS || t < dev->backoff_until_ms)
				continue;

			/* Already confirmed ON via periodic GIP_CMD_STATUS since last idle/input */
			if (dev->controller_awake && dev->status_verified)
				continue;

			/* Avoid back-to-back usbmon peeks on unrelated control traffic (e.g. lsusb) */
			if (t - dev->last_peek_ms < PEEK_RETRY_COOLDOWN_MS)
				continue;

			if (g_verbose) {
				fprintf(stderr,
				        "xpad-gip-wake: %s urbnum jumped to %llu without input -> peeking usbmon%d\n",
				        dev->intf_name, (unsigned long long)cur_urb, dev->busnum);
			}

			dev->last_peek_ms = t;
			enum peek_result pr = peek_usbmon_for_announce(dev);

			/* Refresh urbnum after the peek window */
			if (read_dev_urbnum(dev, &cur_urb)) {
				dev->last_urbnum = cur_urb;
				dev->urb_last_change_ms = now_ms();
			}

			switch (pr) {
			case PEEK_ANNOUNCE:
				rebind_device(dev);
				break;
			case PEEK_STATUS:
				if (g_verbose) {
					fprintf(stderr, "xpad-gip-wake: %s confirmed ON (GIP_CMD_STATUS)\n",
					        dev->intf_name);
				}
				dev->controller_awake = true;
				dev->status_verified = true;
				break;
			case PEEK_INPUT:
				dev->last_input_ms = now_ms();
				dev->controller_awake = true;
				dev->status_verified = false;
				break;
			case PEEK_NONE:
			case PEEK_ERROR:
				break;
			}
		}

		sleep_ms(POLL_INTERVAL_MS);
	}

	for (int i = 0; i < MAX_DEVICES; i++) {
		if (devs[i].active)
			close_dev(&devs[i]);
	}

	fprintf(stderr, "xpad-gip-wake: stopped\n");
	return 0;
}
