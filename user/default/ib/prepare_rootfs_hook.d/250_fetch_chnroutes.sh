echo 'chnroutes: fetching the latest APNIC CN routes (bounded to 60s) ...'
export IPKG_INSTROOT=$1
timeout 60 sh -x ${IPKG_INSTROOT}/usr/bin/fetch-chnroutes.sh || \
	echo "chnroutes: fetch timed out or failed, keeping packaged chnroutes"