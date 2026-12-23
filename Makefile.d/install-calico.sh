#!/bin/bash
set -eu -o pipefail

# The CNI choice is recorded in /run/u7s-cni by
# ../Dockerfile.d/u7s-entrypoint.sh (the CNI environment variable is not
# reliable here; see the comment in the entrypoint). CNI=calico enables the
# Calico-specific hacks of the entrypoint.
if [ "$(cat /run/u7s-cni 2>/dev/null)" != "calico" ]; then
	echo >&2 "CNI has to be explicitly set to \"calico\" on creating the node: \`CNI=calico make up\`"
	exit 1
fi

# Default: 4789 (the IANA-assigned VXLAN port).
# Set via the Makefile (../Makefile).
: "${PORT_CALICO:?}"
# Must correspond to the podSubnet of kubeadm-config.yaml.
# Set via the Makefile (../Makefile).
: "${POD_SUBNET:?}"

# Install the Calico CRDs, shipped in a chart separate from tigera-operator.
# `helm template | kubectl apply --server-side` is the installation method
# documented in the tigera-operator chart, as some of the CRDs exceed the
# size limit of the client-side apply.
helm template calico-crds /calico/crd.projectcalico.org.v1 | kubectl apply --server-side -f -
kubectl wait --timeout=1m --for=condition=established \
	crd/installations.operator.tigera.io crd/felixconfigurations.crd.projectcalico.org

# Install tigera-operator with the values rendered from
# ../calico-helm-values.yaml .
#
# Not `helm upgrade --install`, as the upgrade conflicts with the fields of
# the Installation object that tigera-operator takes the ownership of
# (e.g., .spec.calicoNetwork.ipPools).
if ! helm --namespace tigera-operator list -q | grep calico; then
	# Create the default FelixConfiguration before tigera-operator starts.
	# The `defaultFelixConfiguration` property of the tigera-operator chart is
	# deprecated since Calico v3.33.
	#
	# The API group has to be crd.projectcalico.org/v1, as projectcalico.org/v3
	# is not available without the Calico API server.
	#
	# - vxlanPort: must correspond to the port published by
	#   ../docker-compose.yaml .
	# - featureDetectOverride: disables the checksum offloading of the VXLAN
	#   device to correct UDP checksums for VXLAN behind NAT, for the same reason
	#   as Flannel's ../Dockerfile.d/etc_udev_rules.d_90-flannel.rules .
	# - externalNodesList: allows VXLAN packets from the sentinel address
	#   169.254.7.115 ("7s"). The port forwarder of the rootless network stack
	#   rewrites the source address of the inbound VXLAN packets, so
	#   ../Dockerfile.d/u7s-entrypoint.sh normalizes it to the sentinel address.
	kubectl apply -f - <<EOF
apiVersion: crd.projectcalico.org/v1
kind: FelixConfiguration
metadata:
  name: default
spec:
  vxlanPort: ${PORT_CALICO}
  featureDetectOverride: "ChecksumOffloadBroken=true"
  externalNodesList:
  - 169.254.7.115/32
EOF
	envsubst '$POD_SUBNET' </usernetes/calico-helm-values.yaml |
		helm install calico /calico/tigera-operator \
			--namespace tigera-operator --create-namespace -f -
fi
