### AnyKernel3 Ramdisk Mod Script
## osm0sis @ xda-developers

### AnyKernel setup
# global properties
properties() { '
kernel.string=whyGOTAO-chmod-linux-v1 (KernelSU-Next + SUSFS + NoMount) for POCO X5 Pro 5G (redwood)
do.devicecheck=1
do.modules=0
do.systemless=1
do.cleanup=1
do.cleanuponabort=0
device.name1=redwood
device.name2=redwoodin
device.name3=
device.name4=
device.name5=
supported.versions=
supported.patchlevels=
supported.vendorpatchlevels=
'; } # end properties


### AnyKernel install
# boot shell variables
BLOCK=boot;
IS_SLOT_DEVICE=1;
RAMDISK_COMPRESSION=auto;
PATCH_VBMETA_FLAG=auto;

# import functions/variables and setup patching - see for reference (DO NOT REMOVE)
. tools/ak3-core.sh;

# boot install (replace kernel Image and flash dtbo.img)
split_boot;
flash_boot;
flash_generic dtbo;
## end boot install


## vendor_boot install (update DTB in vendor_boot if dtb was staged by ak3-core.sh)
if [ -d "$AKHOME/vendor_boot-files" ] && [ -e "/dev/block/bootdevice/by-name/vendor_boot$SLOT" ]; then
  BLOCK=vendor_boot;
  IS_SLOT_DEVICE=1;
  RAMDISK_COMPRESSION=auto;
  PATCH_VBMETA_FLAG=auto;

  reset_ak;
  split_boot;
  flash_boot;
fi;
## end vendor_boot install
