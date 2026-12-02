#!/usr/bin/env bash
set -Eeo pipefail
HAPROXY_VERSION="v3.4.9"
PCRE2_VERSION="10.47"
OPENSSL_VERSION="3.5.6"
ZLIB_VERSION="v1.3.2"
LUA_VERSION="v5.4.8"
OPENSSL_AWSLC_VERSION="v1.72.0"
USE_OPENSSL_AWSLC="0"
USE_QUIC="0"

while [ $# -gt 0 ]; do
    case "${1:-}" in
        --HAPROXY_VERSION|--haproxy-version)
            HAPROXY_VERSION="$2"
            shift
            ;;
        --PCRE2_VERSION|--pcre2-version)
            PCRE2_VERSION="$2"
            shift
            ;;
        --OPENSSL_VERSION|--openssl-version)
            OPENSSL_VERSION="$2"
            shift
            ;;
        --ZLIB_VERSION|--zlib-version)
            ZLIB_VERSION="$2"
            shift
            ;;
        --LUA_VERSION|--lua-version)
            LUA_VERSION="$2"
            shift
            ;;
        --OPENSSL_AWSLC_VERSION|--openssl-awslc-version)
            OPENSSL_AWSLC_VERSION="$2"
            shift
            ;;
        --USE_OPENSSL_AWSLC)
            USE_OPENSSL_AWSLC="$2"
            shift
            ;;
        --USE_QUIC)
            USE_QUIC="$2"
            shift
            ;;
        --*)
            echo "Illegal option $1"
            ;;
    esac
    shift $(( $# > 0 ? 1 : 0 ))
done



WORK_DIR="/tmp/haproxy-build"
INSTALL_DIR="/opt/haproxy-static"
mkdir -p $WORK_DIR $INSTALL_DIR

# git clone 重试：网络抖动可恢复，但 tag/URL 写错这类永久错误要快速失败，
# 否则 while true 会一直重试到 CI 超时。
MAX_RETRY=5
retry_git() {
    local args=("$@")
    local last="${args[${#args[@]}-1]}"
    local target=""
    local attempt=1

    case "${last}" in
        http://*|https://*|git@*|ssh://*) ;;
        *) target="${last}" ;;
    esac
    if [ -z "${target}" ]; then
        # git 用 URL 末段去掉 .git 作为默认目录名
        local base="${last##*/}"
        target="${base%.git}"
    fi

    while [ "${attempt}" -le "${MAX_RETRY}" ]; do
        # 上次失败可能留下半成品目录，git clone 会因此报 "already exists"
        if [ -e "${target}" ]; then
            rm -rf "${target}"
        fi
        if git clone "$@"; then
            return 0
        fi
        echo "git clone failed (${attempt}/${MAX_RETRY}), retry: $*" >&2
        attempt=$((attempt + 1))
        sleep 5
    done
    echo "git clone failed after ${MAX_RETRY} attempts: $*" >&2
    return 1
}

apk add --no-cache build-base libtool automake autoconf linux-headers git perl cmake readline-dev coreutils musl-dev linux-headers go

rm -rf ${WORK_DIR:?}/*
pushd $WORK_DIR >/dev/null 2>&1 || exit 1
retry_git --recursive --depth 1 -b $ZLIB_VERSION            https://github.com/madler/zlib.git
retry_git --recursive --depth 1 -b pcre2-$PCRE2_VERSION     https://github.com/PCRE2Project/pcre2.git
retry_git --recursive --depth 1 -b openssl-$OPENSSL_VERSION https://github.com/openssl/openssl.git

retry_git --recursive --depth 1 -b $OPENSSL_AWSLC_VERSION   https://github.com/aws/aws-lc.git

BASE_VER=${HAPROXY_VERSION#v}
MAJOR_VER=$(echo "$BASE_VER" | cut -d. -f1-2)
HAPROXY_GIT_URL="https://git.haproxy.org/git/haproxy-${MAJOR_VER}.git/"
echo "Targeting haproxy ${HAPROXY_VERSION} Repo: $HAPROXY_GIT_URL"

retry_git --recursive --depth 1 --branch "v$BASE_VER" "$HAPROXY_GIT_URL" "haproxy-$BASE_VER"


arch="$(uname -m)"

if [ "${USE_OPENSSL_AWSLC}" = "1" ];then

echo "Building ${arch} aws-lc (Static)..."
pushd aws-lc >/dev/null 2>&1 || exit 1
mkdir build
pushd build >/dev/null 2>&1 || exit 1
cmake -DCMAKE_INSTALL_PREFIX=$INSTALL_DIR -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=0 ..
make -j$(nproc)
make install
popd

echo "Building ${arch} aws-lc end"
tree ./build
popd || exit 1

else


echo "Building ${arch} OpenSSL (Static)..."
pushd openssl >/dev/null 2>&1 || exit 1
./config --prefix=$INSTALL_DIR -static
make -j"$(nproc)"
make -j$(nproc) install_sw
echo "Building ${arch} OpenSSL end"
tree ${INSTALL_DIR}
popd || exit 1


fi





echo "Building ${arch} Zlib (Static)..."
pushd zlib >/dev/null 2>&1 || exit 1
./configure --static --prefix=$INSTALL_DIR
make -j$(nproc) install
echo "Building ${arch} Zlib end"
tree ${INSTALL_DIR}
popd || exit 1


echo "Building ${arch} PCRE2 (Static)..."
pushd pcre2 >/dev/null 2>&1 || exit 1
./autogen.sh
./configure --prefix=$INSTALL_DIR --enable-pcre2-8 --enable-jit --disable-shared
make -j$(nproc) install
echo "Building ${arch} PCRE2 end"
tree ${INSTALL_DIR}
popd || exit 1







echo "Building ${arch} HAProxy (Full Static)..."
pushd "haproxy-$BASE_VER" >/dev/null 2>&1 || exit 1

set -x
if [ "${arch}" = "aarch64" ]; then
    ssl_args="USE_OPENSSL=1 SSL_INC=$INSTALL_DIR/include SSL_LIB=${INSTALL_DIR}/lib"
    ssl_libs="${INSTALL_DIR}/lib/libssl.a ${INSTALL_DIR}/lib/libcrypto.a"
else
    ssl_args="USE_OPENSSL=1 SSL_INC=$INSTALL_DIR/include SSL_LIB=${INSTALL_DIR}/lib64"
    ssl_libs="${INSTALL_DIR}/lib64/libssl.a ${INSTALL_DIR}/lib64/libcrypto.a"
fi

if [ "${USE_OPENSSL_AWSLC}" = "1" ];then
    ssl_args="USE_OPENSSL=1 SSL_INC=$INSTALL_DIR/include SSL_LIB=${INSTALL_DIR}/lib"
    ssl_libs="${INSTALL_DIR}/lib/libssl.a ${INSTALL_DIR}/lib/libcrypto.a"
fi

# USE_LUA=1 LUA_INC=${WORK_DIR}/lua LUA_LIB=${WORK_DIR}/lua
# ${WORK_DIR}/lua/liblua.a

# USE_LUA=1 LUA_INC=${WORK_DIR}/lua LUA_LIB=${WORK_DIR}/lua
# ${WORK_DIR}/lua/liblua.a

if [[ "${LUA_VERSION}" == *-dev* ]]; then
    # apk add lua5.4-dev
    lua_pkg="lua${LUA_VERSION}"

    if [[ "$LUA_VERSION" =~ ^lua([0-9]+\.[0-9]+)-dev$ ]]; then
        lua_pkg="${LUA_VERSION}"
    fi


    apk add --no-cache "${lua_pkg}"
    
    lua_ver_no="${LUA_VERSION#lua}"
    lua_ver_no="${lua_ver_no%-dev}"
    echo "lua_ver_no=${lua_ver_no}"

    # /usr/lib/lua5.4/liblua.a
    # /usr/include/lua5.4/lua.h

    lua_inc_path="/usr/include/lua${lua_ver_no}"
    lua_lib_path="/usr/lib/lua${lua_ver_no}"

    lua_args="USE_LUA=1 LUA_INC=${lua_inc_path} LUA_LIB=${lua_lib_path}"
    lua_libs="${lua_lib_path}/liblua.a"

else
    retry_git --recursive --depth 1 -b $LUA_VERSION             https://github.com/lua/lua.git

    echo "Building ${arch} lua"
    pushd lua >/dev/null 2>&1 || exit 1
    ## remove -march=native
    sed -i 's/-march=native//g' makefile
    make -j"$(nproc)"
    echo "Building ${arch} lua end"
    tree .
    popd || exit 1

    lua_args="USE_LUA=1 LUA_INC=${WORK_DIR}/lua LUA_LIB=${WORK_DIR}/lua"
    lua_libs="${WORK_DIR}/lua/liblua.a"
    if [ "${arch}" = "aarch64" ]; then
        lua_args="";
        lua_libs="";
    fi
fi

quic_args="USE_QUIC="
if [ "${USE_QUIC}" = "1" ]; then
    quic_args="USE_QUIC=1"
else

    # include/haproxy/quic_tls-t.h:272:37: error: field 'level' has incomplete type
    # v3.0.9 do NOT open USE_QUIC=1
    version=${HAPROXY_VERSION#v}
    major_version=$(echo $version | cut -d '.' -f 1)
    minor_version=$(echo $version | cut -d '.' -f 2)

    version_number=$((major_version * 10 + minor_version))
    if [ $version_number -gt 30 ]; then
        quic_args="USE_QUIC=1"
    fi
    echo "version_number=${version_number} ${quic_args}"
    

fi

make -j$(nproc) \
TARGET=linux-musl \
USE_PROMEX=1 \
USE_PTHREAD_EMULATION=1 \
USE_GETADDRINFO=1  \
${quic_args} \
USE_PCRE2_JIT=1 \
USE_PCRE2=1 PCRE2_INC=$INSTALL_DIR/include PCRE2_LIB=$INSTALL_DIR/lib \
${ssl_args} ${lua_args} \
USE_ZLIB=1 ZLIB_INC=$INSTALL_DIR/include ZLIB_LIB=$INSTALL_DIR/lib \
LDFLAGS="-static -no-pie" \
ADDLIB="${ssl_libs} ${lua_libs} ${INSTALL_DIR}/lib/libpcre2-8.a ${INSTALL_DIR}/lib/libz.a -lpthread -ldl" \
CC="gcc -static"
#CFLAGS="-fvect-cost-model=very-cheap"


echo "Strip:"
strip ./haproxy || echo "strip failed, keep symbols"

echo "Verification:"
file ./haproxy
#ldd ./haproxy || true
if ./haproxy -vv; then
  make PREFIX=$INSTALL_DIR install
else
  echo "./haproxy -vv Error, will not install"
fi
set +x
popd || exit 1