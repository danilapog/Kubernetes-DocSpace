#!/usr/bin/env bash
# Address of the portal for the tests on the runner, sourced by deploy-test.sh and chaos.sh.
# kind: a NodePort (manifests/router-nodeport.yaml). `kubectl port-forward` is not used, it dies
# with the pod it is bound to. The node IP is read every time: it can change after a node restart.
portal_url() {
  if [[ "${PLATFORM:-kind}" == openshift ]]; then
    echo "http://${ROUTE_HOST:?}"
  else
    echo "http://$(kubectl get nodes -o jsonpath='{.items[0].status.addresses[?(@.type=="InternalIP")].address}' 2> /dev/null):30892"
  fi
}
