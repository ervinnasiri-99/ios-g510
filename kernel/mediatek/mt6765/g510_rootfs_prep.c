/*
 * SPDX-License-Identifier: MIT
 * Pre-launchd rootfs adjustments for General Mobile GM 21 Plus (`G510`, `mp_gpu=0`
 * software CoreUI fallback on PowerVR GE8320 before native GPU acceleration).
 *
 * Called once from `bsd/kern/bsd_init.c` after `rootvnode` is mounted read-write
 * and before `load_init_program(p)` executes `/sbin/launchd`.
 */
#if defined(ARM64_BOARD_CONFIG_MT6781)
#include <sys/param.h>
#include <sys/systm.h>
#include <sys/types.h>
#include <pexpert/pexpert.h>
#include <sys/proc.h>
#include <sys/vnode.h>
#include <sys/vnode_internal.h>
#include <sys/fcntl.h>
#include <sys/uio.h>
#include <sys/stat.h>

extern int mapple_kern_rename(const char *from, const char *to);
extern int mapple_kern_mkdir(const char *path, int mode);
void g510_rootfs_prep(void);

#define G510_MOBILE_UID ((uid_t)501)
#define G510_XML_BUF_CAP 32768u

static char s_xml_buf[G510_XML_BUF_CAP];

static void
g510_mkdir_p(const char *filepath)
{
	char dir[256];
	strlcpy(dir, filepath, sizeof(dir));
	for (char *p = dir + 1; *p; p++) {
		if (*p == '/') {
			*p = 0;
			(void)mapple_kern_mkdir(dir, 0755);
			*p = '/';
		}
	}
}

static int
g510_write_file(const char *path, const void *data, size_t len, uid_t uid, gid_t gid, int mode)
{
	vfs_context_t ctx = vfs_context_kernel();
	vnode_t vp = NULLVP;
	g510_mkdir_p(path);
	int err = vnode_open(path, O_CREAT | O_TRUNC | FWRITE | O_NOFOLLOW, mode & 07777, VNODE_LOOKUP_NOFOLLOW, &vp, ctx);
	if (err != 0) {
		printf("G510 ROOTFS: create %s failed (%d)\n", path, err);
		return err;
	}
	int resid = 0;
	err = vn_rdwr(UIO_WRITE, vp, (caddr_t)(uintptr_t)data, (int)len, 0, UIO_SYSSPACE, IO_NOAUTH | IO_UNIT,
	    vfs_context_ucred(ctx), &resid, vfs_context_proc(ctx));
	struct vnode_attr va;
	VATTR_INIT(&va);
	VATTR_SET(&va, va_uid, uid);
	VATTR_SET(&va, va_gid, gid);
	VATTR_SET(&va, va_mode, (mode_t)(mode & 07777));
	(void)vnode_setattr(vp, &va, ctx);
	vnode_close(vp, FWRITE, ctx);
	if (err != 0 || resid != 0) {
		printf("G510 ROOTFS: write %s err=%d resid=%d\n", path, err, resid);
		return err ? err : EIO;
	}
	return 0;
}

static size_t
g510_disable_xml_key(char *buf, size_t len, size_t cap, const char *key_prefix)
{
	size_t plen = strlen(key_prefix);
	for (size_t i = 0; i + plen < len; i++) {
		if (strncmp(buf + i, key_prefix, plen) != 0) {
			continue;
		}
		char *dopen = strnstr(buf + i, "<dict>", len - i);
		if (!dopen) {
			continue;
		}
		size_t doff = (size_t)(dopen - buf);
		char *dclose = strnstr(dopen, "</dict>", len - doff);
		if (!dclose) {
			continue;
		}
		size_t dlen = (size_t)(dclose - dopen);
		char *t = strnstr(dopen, "<true/>", dlen);
		if (t && len + 1 < cap) {
			size_t off = (size_t)(t - buf);
			memmove(buf + off + 8, buf + off + 7, len - (off + 7) + 1);
			memcpy(buf + off, "<false/>", 8);
			len += 1;
		}
		i = (size_t)(dclose - buf);
	}
	return len;
}

static void
g510_patch_xml_plist(const char *path, const char *key_prefix, const char *fallback_xml)
{
	vfs_context_t ctx = vfs_context_kernel();
	vnode_t vp = NULLVP;
	int err = vnode_open(path, FREAD, 0, 0, &vp, ctx);
	if (err == 0) {
		off_t fsz = 0;
		(void)vnode_size(vp, &fsz, ctx);
		if (fsz > 0 && (size_t)fsz < G510_XML_BUF_CAP - 64u) {
			int resid = 0;
			err = vn_rdwr(UIO_READ, vp, s_xml_buf, (int)fsz, 0, UIO_SYSSPACE, IO_NOAUTH | IO_UNIT,
			    vfs_context_ucred(ctx), &resid, vfs_context_proc(ctx));
			vnode_close(vp, FREAD, ctx);
			if (err == 0 && resid == 0) {
				size_t len = (size_t)fsz;
				s_xml_buf[len] = 0;
				if (strncmp(s_xml_buf, "<?xml", 5) == 0) {
					size_t new_len = g510_disable_xml_key(s_xml_buf, len, G510_XML_BUF_CAP, key_prefix);
					if (new_len != len) {
						(void)g510_write_file(path, s_xml_buf, new_len, 0, 0, 0644);
						printf("G510 ROOTFS: patched XML %s\n", path);
					}
					return;
				}
				printf("G510 ROOTFS: %s is bplist00 (fallback=%s)\n", path, fallback_xml ? "yes" : "no");
			}
		} else {
			vnode_close(vp, FREAD, ctx);
		}
	}
	if (fallback_xml) {
		(void)g510_write_file(path, fallback_xml, strlen(fallback_xml), 0, 0, 0644);
		printf("G510 ROOTFS: wrote fallback XML %s\n", path);
	}
}

static int
g510_patch_dsc_8(vnode_t vp, vfs_context_t ctx, off_t off, const uint8_t old_b[8], const uint8_t new_b[8], const char *what)
{
	uint8_t cur[8];
	int resid = 0;
	int err = vn_rdwr(UIO_READ, vp, (caddr_t)cur, 8, off, UIO_SYSSPACE, IO_NOAUTH | IO_UNIT,
	    vfs_context_ucred(ctx), &resid, vfs_context_proc(ctx));
	if (err != 0 || resid != 0) {
		printf("G510 ROOTFS: dsc read 0x%llx (%s) failed err=%d\n", (unsigned long long)off, what, err);
		return err ? err : EIO;
	}
	if (memcmp(cur, new_b, 8) == 0) {
		printf("G510 ROOTFS: dsc +0x%llx %s already patched\n", (unsigned long long)off, what);
		return 0;
	}
	if (memcmp(cur, old_b, 8) != 0) {
		printf("G510 ROOTFS: dsc +0x%llx unexpected bytes %02x%02x%02x%02x%02x%02x%02x%02x\n",
		    (unsigned long long)off, cur[0], cur[1], cur[2], cur[3], cur[4], cur[5], cur[6], cur[7]);
		return EINVAL;
	}
	err = vn_rdwr(UIO_WRITE, vp, (caddr_t)(uintptr_t)new_b, 8, off, UIO_SYSSPACE, IO_NOAUTH | IO_UNIT,
	    vfs_context_ucred(ctx), &resid, vfs_context_proc(ctx));
	if (err == 0 && resid == 0) {
		printf("G510 ROOTFS: dsc +0x%llx %s patched\n", (unsigned long long)off, what);
		return 0;
	}
	return err ? err : EIO;
}

void
g510_rootfs_prep(void)
{
	if (rootvnode == NULLVP) {
		return;
	}
	uint32_t mp_gpu = 0;
	(void)PE_parse_boot_argn("mp_gpu", &mp_gpu, sizeof(mp_gpu));
	if (mp_gpu != 0) {
		return;
	}

	vfs_context_t ctx = vfs_context_kernel();
	vnode_t vp = NULLVP;

	uint32_t mp_bt = 0;
	(void)PE_parse_boot_argn("mp_bt_steps", &mp_bt, sizeof(mp_bt));
	if (mp_bt != 0) {
		(void)mapple_kern_rename("/usr/sbin/bluetoothd.disabled", "/usr/sbin/bluetoothd");
	} else {
		(void)mapple_kern_rename("/usr/sbin/bluetoothd", "/usr/sbin/bluetoothd.disabled");
	}
	(void)mapple_kern_mkdir("/usr/share/firmware/wifi", 0755);
	(void)mapple_kern_mkdir("/usr/share/firmware/wifi/viva", 0755);
	(void)mapple_kern_mkdir("/usr/share/firmware/gpu", 0755);

	static const char *const sentinel = "/private/var/db/.g510_gpunone_v1";
	if (vnode_open(sentinel, FREAD, 0, 0, &vp, ctx) == 0) {
		vnode_close(vp, FREAD, ctx);
		printf("G510 ROOTFS: gpu=none prep already applied\n");
		return;
	}

	printf("G510 ROOTFS: applying gpu=none pre-launchd adaptations\n");

	(void)mapple_kern_rename("/System/Library/Extensions/MappleMTLDriver.bundle",
	    "/System/Library/Extensions/MappleMTLDriver.bundle.disabled");
	(void)mapple_kern_rename("/System/Library/Audio/Plug-Ins/HAL/MappleAudio.driver",
	    "/System/Library/Audio/Plug-Ins/HAL/MappleAudio.driver.disabled");
	(void)mapple_kern_rename("/Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin",
	    "/Library/Audio/Plug-Ins/HAL/VirtualAudio.plugin.disabled");

	static const char global_prefs_xml[] =
	    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
	    "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
	    "<plist version=\"1.0\">\n"
	    "<dict>\n"
	    "\t<key>CUIAllowDebugPrefs</key>\n"
	    "\t<true/>\n"
	    "\t<key>CUIAllowHardwareRendering</key>\n"
	    "\t<false/>\n"
	    "</dict>\n"
	    "</plist>\n";
	(void)g510_write_file("/private/var/mobile/Library/Preferences/.GlobalPreferences.plist",
	    global_prefs_xml, sizeof(global_prefs_xml) - 1, G510_MOBILE_UID, G510_MOBILE_UID, 0600);
	(void)g510_write_file("/private/var/root/Library/Preferences/.GlobalPreferences.plist",
	    global_prefs_xml, sizeof(global_prefs_xml) - 1, 0, 0, 0600);

	static const char accessibility_xml[] =
	    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
	    "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
	    "<plist version=\"1.0\">\n"
	    "<dict>\n"
	    "\t<key>ReduceMotionEnabled</key>\n"
	    "\t<true/>\n"
	    "\t<key>EnhancedBackgroundContrastEnabled</key>\n"
	    "\t<true/>\n"
	    "\t<key>ReduceMotionReduceSlideTransitionsPreference</key>\n"
	    "\t<true/>\n"
	    "\t<key>AXSDidResetD22Preferences</key>\n"
	    "\t<true/>\n"
	    "</dict>\n"
	    "</plist>\n";
	(void)g510_write_file("/private/var/mobile/Library/Preferences/com.apple.Accessibility.plist",
	    accessibility_xml, sizeof(accessibility_xml) - 1, G510_MOBILE_UID, G510_MOBILE_UID, 0600);

	static const char extkit_fallback_xml[] =
	    "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
	    "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
	    "<plist version=\"1.0\">\n"
	    "<dict>\n"
	    "\t<key>enforce_xpc_cache_code_signing</key>\n"
	    "\t<dict>\n"
	    "\t\t<key>Enabled</key>\n"
	    "\t\t<false/>\n"
	    "\t</dict>\n"
	    "</dict>\n"
	    "</plist>\n";
	g510_patch_xml_plist("/System/Library/FeatureFlags/Domain/ExtensionKit.plist",
	    "<key>enforce_xpc_cache_code_signing</key>", extkit_fallback_xml);
	g510_patch_xml_plist("/System/Library/FeatureFlags/Domain/SpringBoard.plist",
	    "<key>Autobahn", NULL);

	static const uint8_t dsc_old1[8] = { 0xf4, 0x4f, 0xbe, 0xa9, 0xfd, 0x7b, 0x01, 0xa9 };
	static const uint8_t dsc_new1[8] = { 0x20, 0x00, 0x80, 0x52, 0xc0, 0x03, 0x5f, 0xd6 };
	static const uint8_t dsc_old2[8] = { 0x20, 0x00, 0x80, 0x52, 0xc0, 0x03, 0x5f, 0xd6 };
	static const uint8_t dsc_new2[8] = { 0x00, 0x00, 0x80, 0x52, 0xc0, 0x03, 0x5f, 0xd6 };

	vnode_t dsc_vp = NULLVP;
	int derr = vnode_open("/System/Library/Caches/com.apple.dyld/dyld_shared_cache_arm64.15", FREAD | FWRITE, 0, 0, &dsc_vp, ctx);
	if (derr == 0) {
		int p1 = g510_patch_dsc_8(dsc_vp, ctx, 0x115c3bc, dsc_old1, dsc_new1, "alwaysForceNoTreatment");
		int p2 = g510_patch_dsc_8(dsc_vp, ctx, 0x115ba34, dsc_old2, dsc_new2, "+_canCacheImages");
		(void)VNOP_FSYNC(dsc_vp, MNT_WAIT, ctx);
		vnode_close(dsc_vp, FREAD | FWRITE, ctx);
		if (p1 == 0 && p2 == 0) {
			static const char ok[] = "ok\n";
			(void)g510_write_file(sentinel, ok, sizeof(ok) - 1, 0, 0, 0644);
			printf("G510 ROOTFS: gpu=none preparation complete\n");
		}
	} else {
		printf("G510 ROOTFS: open dsc failed (%d)\n", derr);
	}
}
#endif /* ARM64_BOARD_CONFIG_MT6781 */
