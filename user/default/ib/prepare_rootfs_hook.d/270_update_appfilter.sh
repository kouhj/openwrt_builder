export IPKG_INSTROOT=$1

# appfilter is only present in targets that select luci-app-oaf/openappfilter.
# Without this guard the hook tries to unpack a feature library for every other
# target, producing confusing tar errors during the image build.
if [ ! -d "${IPKG_INSTROOT}/etc/appfilter" ]; then
	echo "appfilter: not installed in this image, skipping feature library"
	exit 0
fi

# The packaged /etc/init.d/appfilter already uses absolute /etc/appfilter and
# /usr paths, which are correct at runtime. Older versions needed a patch that
# prepended ${IPKG_INSTROOT}; the current package (6.1.x) no longer does, and
# running patch non-interactively used to hang the image build on a missing
# context/file. Do not patch the init script any more.

FEATURE_LIB="${DL_CACHE_DIR:-}/feature_lib.tar.gz"
if [ -f "${FEATURE_LIB}" ]; then
	# Only add the optional feature list/icons; the package ships
	# feature_cn.cfg and the LuCI assets by itself.
	tar zxf "${FEATURE_LIB}" -C "${IPKG_INSTROOT}/etc/appfilter/" ./feature.cfg 2>/dev/null || \
		echo "appfilter: warning: ${FEATURE_LIB} has no ./feature.cfg, keeping packaged one"
	tar zxf "${FEATURE_LIB}" -C "${IPKG_INSTROOT}/www/luci-static/resources/" ./app_icons 2>/dev/null || \
		echo "appfilter: warning: ${FEATURE_LIB} has no ./app_icons, keeping packaged icons"
else
	echo "appfilter: warning: ${FEATURE_LIB} missing, keeping packaged feature.cfg/app_icons"
fi

exit 0
