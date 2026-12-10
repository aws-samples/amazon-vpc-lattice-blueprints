#!/bin/bash
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
#
# Eclipse Mosquitto in a container, with MQTT on 1883. The internal Network Load Balancer in front of it terminates TLS.
# The broker accepts anonymous clients: the proxy has already authenticated the device, and the security group only lets the load balancer in.
set -euo pipefail

dnf install -y docker
systemctl enable --now docker

install -d /etc/mosquitto
cat > /etc/mosquitto/mosquitto.conf <<'CONF'
listener 1883
allow_anonymous true
log_dest stdout
CONF

# The first pull imports the image from Amazon ECR Public into the cached repository, which can take a few seconds
aws ecr get-login-password --region ${region} | docker login --username AWS --password-stdin ${registry}
for attempt in 1 2 3 4 5; do
  docker pull ${image} && break
  sleep $((attempt * 10))
done

docker run -d --name mosquitto --restart always -p 1883:1883 \
  -v /etc/mosquitto/mosquitto.conf:/mosquitto/config/mosquitto.conf:ro \
  ${image}
