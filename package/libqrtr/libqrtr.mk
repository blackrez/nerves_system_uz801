################################################################################
#
# libqrtr — userspace library for Qualcomm's QRTR IPC router
#
# rmtfs links against this (-lqrtr). Buildroot ships libqrtr-glib, which is a
# different project (GLib bindings used by ModemManager), so the C library from
# linux-msm/qrtr is packaged here.
#
################################################################################

LIBQRTR_VERSION = 29e36ae164389580a0f8ea7a7fdb728140ae978d
LIBQRTR_SITE = $(call github,linux-msm,qrtr,$(LIBQRTR_VERSION))
LIBQRTR_LICENSE = BSD-3-Clause
LIBQRTR_LICENSE_FILES = LICENSE
LIBQRTR_INSTALL_STAGING = YES

$(eval $(meson-package))
