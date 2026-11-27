################################################################################
#
# rmtfs — Qualcomm Remote Filesystem Service
#
# Only the daemon is installed: the upstream install target also drops systemd
# units (this system has no systemd) and udev rules we do not need.
#
################################################################################

RMTFS_VERSION = b30a3eb38f9af283f18dbd3c7755653efc52c094
RMTFS_SITE = $(call github,linux-msm,rmtfs,$(RMTFS_VERSION))
RMTFS_LICENSE = BSD-3-Clause
RMTFS_LICENSE_FILES = LICENSE
RMTFS_DEPENDENCIES = libqrtr

# The upstream Makefile does `LDFLAGS += -lqrtr -ludev -lpthread`, but
# command-line variables override += in make, so the libraries are spelled out
# here together with the staging paths.
define RMTFS_BUILD_CMDS
	$(TARGET_MAKE_ENV) $(MAKE) $(TARGET_CONFIGURE_OPTS) -C $(@D) \
		CFLAGS="$(TARGET_CFLAGS) -I$(STAGING_DIR)/usr/include -Wall -O2" \
		LDFLAGS="$(TARGET_LDFLAGS) -L$(STAGING_DIR)/usr/lib -lqrtr -ludev -lpthread" \
		rmtfs
endef

define RMTFS_INSTALL_TARGET_CMDS
	$(INSTALL) -D -m 0755 $(@D)/rmtfs $(TARGET_DIR)/usr/bin/rmtfs
endef

$(eval $(generic-package))
