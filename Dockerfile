# MyView Lidar ROS bridge (Path A).
#
# Runs the official Livox stack (Livox-SDK2 + livox_ros_driver2) for a
# Mid-360 / Mid-360s LiDAR, feeds it into hku-mars/Point-LIO for
# odometry + a world-frame registered cloud, and forwards both (plus raw
# IMU) to MyView via a thin Python relay.
#
# Pinning policy:
#   * Base image:   `ros:noetic-ros-base-focal` (Ubuntu 20.04 + ROS1).
#                   Point-LIO / livox_ros_driver2 ship ROS1 support for
#                   noetic only, so we're locked to focal.
#   * SDK / nodes:  cloned at build time from the official Livox / HKU-MARS
#                   github repos. No git refs pinned right now — all three
#                   are tagged-release-free repos so we track master/main.
#                   If you need byte-stable builds, set the *_REF args
#                   below to specific commits.
#
# Build:
#   docker compose build
# Run:
#   cp .env.example .env  # set MYVIEW_SERVER_URL, MYVIEW_BRIDGE_TOKEN, LIDAR_IP
#   docker compose up

FROM ros:noetic-ros-base-focal

ARG LIVOX_SDK2_REPO=https://github.com/Livox-SDK/Livox-SDK2.git
ARG LIVOX_SDK2_REF=master
ARG LIVOX_DRIVER2_REPO=https://github.com/Livox-SDK/livox_ros_driver2.git
ARG LIVOX_DRIVER2_REF=master
ARG POINT_LIO_REPO=https://github.com/hku-mars/Point-LIO.git
ARG POINT_LIO_REF=master

# Set GIT_SSL_NO_VERIFY=1 (build arg) to skip TLS verification for the three
# github clones. Needed when the build network sits behind an intercepting
# proxy / firewall that re-signs HTTPS (common in some LANs / regions) and
# git fails with "server certificate verification failed. CAfile: none".
# Prefer overriding *_REPO with a reachable mirror instead of disabling
# verification when you can; only flip this on for a trusted network.
ARG GIT_SSL_NO_VERIFY=0

ENV DEBIAN_FRONTEND=noninteractive
ENV ROS_DISTRO=noetic

# ── System deps ───────────────────────────────────────────────────────
#
# build-essential / cmake — to build Livox-SDK2 (C++ static/shared lib),
# livox_ros_driver2 and Point-LIO from source.
# python3 + websocket-client + numpy — the Python relay.
# ros-noetic-* — ROS1 message types and pcl_conversions used by
# livox_ros_driver2 / Point-LIO. ros-noetic-ros-base only ships the core;
# we have to add sensor_msgs / nav_msgs / pcl_ros / pcl_conversions /
# rosbag explicitly.
RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential \
        cmake \
        git \
        ca-certificates \
        iproute2 \
        iputils-ping \
        libpcl-dev \
        libeigen3-dev \
        libboost-dev \
        libboost-system-dev \
        libboost-thread-dev \
        libboost-chrono-dev \
        ros-noetic-pcl-ros \
        ros-noetic-pcl-conversions \
        ros-noetic-tf \
        ros-noetic-tf2-ros \
        ros-noetic-tf-conversions \
        ros-noetic-eigen-conversions \
        ros-noetic-rosbag \
        python3-pip \
        python3-rosdep \
        python3-catkin-tools \
    && command -v ip >/dev/null \
    && ip -Version \
    && rm -rf /var/lib/apt/lists/*

# ── Python relay deps ────────────────────────────────────────────────
COPY relay/requirements.txt /tmp/relay-requirements.txt
RUN pip3 install --no-cache-dir -r /tmp/relay-requirements.txt

# ── Livox-SDK2 (C library livox_ros_driver2 links against) ───────────
WORKDIR /opt
RUN if [ "${GIT_SSL_NO_VERIFY}" = "1" ]; then git config --global http.sslVerify false; fi \
    && for i in 1 2 3; do \
         git clone --depth 1 --branch ${LIVOX_SDK2_REF} ${LIVOX_SDK2_REPO} Livox-SDK2 && break; \
         echo "[build] Livox-SDK2 clone attempt $i failed; retrying…"; sleep 3; \
       done \
    && test -d Livox-SDK2/.git \
    && mkdir -p Livox-SDK2/build \
    && cd Livox-SDK2/build \
    && cmake .. -DCMAKE_BUILD_TYPE=Release \
    && make -j$(nproc) \
    && make install \
    && ldconfig

# ── Set up the catkin workspace ──────────────────────────────────────
ENV CATKIN_WS=/opt/catkin_ws
RUN mkdir -p ${CATKIN_WS}/src

WORKDIR ${CATKIN_WS}/src

# livox_ros_driver2 ships two package manifests (ROS1 / ROS2); the ROS1
# one has to be copied to package.xml before catkin will pick it up.
RUN if [ "${GIT_SSL_NO_VERIFY}" = "1" ]; then git config --global http.sslVerify false; fi \
    && for i in 1 2 3; do \
         git clone --depth 1 --branch ${LIVOX_DRIVER2_REF} ${LIVOX_DRIVER2_REPO} livox_ros_driver2 && break; \
         echo "[build] livox_ros_driver2 clone attempt $i failed; retrying…"; sleep 3; \
       done \
    && test -d livox_ros_driver2/.git \
    && cp -f livox_ros_driver2/package_ROS1.xml livox_ros_driver2/package.xml

# Point-LIO (hku-mars) was written against the older `livox_ros_driver`
# package name/message types. Retarget every reference to `livox_ros_driver2`
# (same CustomMsg layout) so it links against the driver we just cloned.
RUN if [ "${GIT_SSL_NO_VERIFY}" = "1" ]; then git config --global http.sslVerify false; fi \
    && for i in 1 2 3; do \
         git clone --depth 1 --branch ${POINT_LIO_REF} ${POINT_LIO_REPO} point_lio && break; \
         echo "[build] Point-LIO clone attempt $i failed; retrying…"; sleep 3; \
       done \
    && test -d point_lio/.git \
    && grep -rl 'livox_ros_driver' point_lio \
         --include='*.h' --include='*.hpp' --include='*.cpp' \
         --include='*.txt' --include='*.xml' --include='*.launch' \
       | xargs --no-run-if-empty sed -i 's/livox_ros_driver/livox_ros_driver2/g' \
    && ! grep -rn 'livox_ros_driver[^2]' point_lio --include='*.h' --include='*.cpp' \
         --include='*.txt' --include='*.xml'

# ── Build the workspace with rosdep + catkin ─────────────────────────
WORKDIR ${CATKIN_WS}
SHELL ["/bin/bash", "-c"]

# rosdep install resolves any missing deps the upstream packages
# haven't bundled. rosdep init was already done by the base image; we
# just update. Network flakiness here is common (rosdep's index lives on
# raw.githubusercontent.com) so we retry, then fall back to the explicit
# apt deps already installed above if the index stays unreachable.
RUN set -e; \
    rosdep_ok=0; \
    for i in 1 2 3; do \
      if rosdep update --rosdistro=${ROS_DISTRO}; then rosdep_ok=1; break; fi; \
      echo "[build] rosdep update attempt $i failed; retrying in 10s…"; \
      sleep 10; \
    done; \
    apt-get update; \
    if [ "$rosdep_ok" = "1" ]; then \
      rosdep install --from-paths src --ignore-src -y --rosdistro=${ROS_DISTRO}; \
    else \
      echo "[build] WARN: rosdep index unreachable — relying on the explicit apt deps above"; \
    fi; \
    rm -rf /var/lib/apt/lists/*

# -DROS_EDITION=ROS1 tells livox_ros_driver2's CMakeLists to build the
# ROS1 node (livox_ros_driver2_node) instead of the ROS2 component.
RUN source /opt/ros/${ROS_DISTRO}/setup.bash \
    && catkin config --extend /opt/ros/${ROS_DISTRO} \
                     --cmake-args -DCMAKE_BUILD_TYPE=Release -DROS_EDITION=ROS1 \
    && catkin build -j$(nproc)

# ── Install the relay + launch files ─────────────────────────────────
COPY relay/    /opt/myview-relay/relay/
COPY launch/   /opt/myview-relay/launch/
COPY config/   /opt/myview-relay/config/
COPY scripts/  /opt/myview-relay/scripts/
COPY entrypoint.sh /opt/myview-relay/entrypoint.sh
RUN chmod +x /opt/myview-relay/entrypoint.sh \
    && chmod +x /opt/myview-relay/scripts/fix-routes.sh \
    && chmod +x /opt/myview-relay/scripts/net-common.sh \
    && test -x "$(command -v ip)"

# Make the relay importable as a normal Python script (no setup.py
# needed; we just append its dir to PYTHONPATH inside the entrypoint).
ENV RELAY_DIR=/opt/myview-relay/relay
ENV LAUNCH_DIR=/opt/myview-relay/launch
ENV CONFIG_DIR=/opt/myview-relay/config
ENV SCRIPTS_DIR=/opt/myview-relay/scripts

# ── Default env (overridable by docker-compose / `docker run -e`) ────
ENV MYVIEW_SERVER_URL=ws://host.docker.internal:3000
ENV MYVIEW_BRIDGE_TOKEN=
ENV MYVIEW_DEVICE_ID=lidar-mid360-ros
# Mid-360 / Mid-360s default static IP is 192.168.1.1XX, where XX is the
# last two digits of the unit's serial number (see README). Confirm with
# the SN sticker on the device or Livox Viewer 2 before deploying.
ENV LIDAR_IP=192.168.1.108
ENV PC_IP=192.168.1.2
ENV FIX_ROUTES=true
ENV LIDAR_INTERFACE=eth0
ENV LAN_INTERFACE=auto
ENV L2_WAIT_TIMEOUT_S=0
ENV LAN_WAIT_TIMEOUT_S=30
ENV MYVIEW_WAIT_TIMEOUT_S=120
ENV L2_UDP_WARMUP_S=5
ENV IMU_SETTLE_S=8
ENV LIO_RESTART_ON_READY=true
ENV RELAY_POSE_SETTLE_S=8
ENV MYVIEW_WAIT=true

# Healthcheck: relay process must keep stdout heartbeats. Docker just
# checks that the bash entrypoint is alive; rospy + the relay handle
# their own internal supervision.
ENTRYPOINT ["/opt/myview-relay/entrypoint.sh"]
