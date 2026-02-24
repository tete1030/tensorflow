#!/bin/bash
# Copyright 2026 The TensorFlow Authors. All Rights Reserved.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

set -euo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel)"

DOCKER_IMAGE="${DOCKER_IMAGE:-tensorflow/build:2.19-python3.11}"
WHEEL_NAME="${WHEEL_NAME:-tensorflow_cpu}"
PYTHON_VERSION="${PYTHON_VERSION:-3.11}"
RESERVE_CPUS="${RESERVE_CPUS:-2}"
RESERVE_RAM_MB="${RESERVE_RAM_MB:-2048}"
MIN_BUILD_RAM_MB="${MIN_BUILD_RAM_MB:-4096}"

WHEEL_OUT_DIR="${WHEEL_OUT_DIR:-${REPO_ROOT}/wheelhouse}"
BAZEL_CACHE_DIR="${BAZEL_CACHE_DIR:-${REPO_ROOT}/.bazel-cache}"
LOG_FILE="${LOG_FILE:-${REPO_ROOT}/build-noavx-capped.log}"
LOG_BASENAME="$(basename "${LOG_FILE}")"

mkdir -p "${WHEEL_OUT_DIR}" "${BAZEL_CACHE_DIR}"

CPU_TOTAL="$(nproc)"
CPU_USE="$((CPU_TOTAL - RESERVE_CPUS))"
if [[ "${CPU_USE}" -lt 1 ]]; then
  CPU_USE=1
fi

MEM_AVAILABLE_MB="$(awk '/MemAvailable:/ {print int($2 / 1024)}' /proc/meminfo)"
RAM_USE_MB="$((MEM_AVAILABLE_MB - RESERVE_RAM_MB))"
if [[ "${RAM_USE_MB}" -lt "${MIN_BUILD_RAM_MB}" ]]; then
  RAM_USE_MB="${MIN_BUILD_RAM_MB}"
fi

echo "Host CPUs=${CPU_TOTAL}, build CPUs=${CPU_USE} (reserve ${RESERVE_CPUS})"
echo "Available RAM=${MEM_AVAILABLE_MB}MB, build RAM=${RAM_USE_MB}MB (reserve ${RESERVE_RAM_MB}MB)"

docker run --rm \
  --name tf-noavx-build-capped \
  --cpus="${CPU_USE}" \
  --memory="${RAM_USE_MB}m" \
  --memory-swap="${RAM_USE_MB}m" \
  -e HOST_UID="$(id -u)" \
  -e HOST_GID="$(id -g)" \
  -v "${REPO_ROOT}:/workspace/tensorflow-src" \
  -v "${WHEEL_OUT_DIR}:/workspace/wheelhouse" \
  -v "${BAZEL_CACHE_DIR}:/root/.cache/bazel" \
  -w /workspace/tensorflow-src \
  "${DOCKER_IMAGE}" \
  bash -lc "
    set -euo pipefail

    export TF_PYTHON_VERSION=${PYTHON_VERSION}
    export PYTHON_BIN_PATH=/usr/bin/python3
    export USE_DEFAULT_PYTHON_LIB_PATH=1
    export TF_NEED_CUDA=0
    export TF_NEED_ROCM=0
    export TF_NEED_TENSORRT=0
    export TF_ENABLE_XLA=0
    export TF_SET_ANDROID_WORKSPACE=0
    export TF_CONFIGURE_IOS=0
    export TF_NEED_OPENCL_SYCL=0
    export TF_NEED_MPI=0
    export TF_DOWNLOAD_CLANG=0
    export TF_NEED_CLANG=0
    export TF_NEED_AWS=0
    export TF_NEED_GCP=0
    export TF_NEED_HDFS=0
    export TF_NEED_KAFKA=0
    export TF_NEED_MKL=0
    export CC_OPT_FLAGS='-Wno-sign-compare -mno-avx -mno-avx2 -mno-fma -msse4.2 -msse4.1'

    yes '' | ./configure

    bazel build //tensorflow/tools/pip_package:wheel \
      --repo_env=WHEEL_NAME=${WHEEL_NAME} \
      --config=opt \
      --define=xnn_enable_avxvnniint8=false \
      --define=xnn_enable_avx512fp16=false \
      --copt=-mno-avx --copt=-mno-avx2 --copt=-mno-fma \
      --cxxopt=-mno-avx --cxxopt=-mno-avx2 --cxxopt=-mno-fma \
      --host_copt=-mno-avx --host_copt=-mno-avx2 --host_copt=-mno-fma \
      --jobs=${CPU_USE} \
      --local_cpu_resources=${CPU_USE} \
      --local_ram_resources=${RAM_USE_MB} \
      2>&1 | tee '/workspace/tensorflow-src/${LOG_BASENAME}'

    WHEEL_PATH=\"\$(python3 -c \"import glob; m=glob.glob('bazel-bin/tensorflow/tools/pip_package/wheel_house/*.whl'); print(m[0] if m else '')\")\"
    if [[ -z \"\${WHEEL_PATH}\" ]]; then
      echo 'ERROR: Wheel artifact not found.'
      exit 2
    fi

    cp -v \"\${WHEEL_PATH}\" /workspace/wheelhouse/
    chown -R \"\${HOST_UID}:\${HOST_GID}\" /workspace/wheelhouse
  "

HOST_WHEEL_PATH="$(python3 - <<PY
import glob
matches = sorted(glob.glob('${WHEEL_OUT_DIR}/*.whl'))
print(matches[-1] if matches else '')
PY
)"

if [[ -z "${HOST_WHEEL_PATH}" ]]; then
  echo "Wheel was not copied to ${WHEEL_OUT_DIR}."
  exit 3
fi

echo "Built wheel: ${HOST_WHEEL_PATH}"
sha256sum "${HOST_WHEEL_PATH}"
