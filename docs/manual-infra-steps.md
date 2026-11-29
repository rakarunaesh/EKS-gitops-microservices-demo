# Manual infrastructure steps

Changes made by hand in AWS or on the cluster, **outside Terraform**. Terraform in
`terraform/` is intentionally left unchanged, so these resources are not in its state.
Record each step here as it is done.

- Region: `ap-south-1`
- Cluster: `terraform-cluster`
- Account: `010728188896`

---

## 1. EBS CSI driver (needed for Loki / Prometheus / Grafana volumes)

**Why:** `loki-0` stayed `Pending` with `pod has unbound immediate PersistentVolumeClaims`.
The cluster had no EBS CSI driver and no `ebs-aws` StorageClass, so no PVC could be provisioned.

Uses EKS Pod Identity (the `eks-pod-identity-agent` addon is already installed), so no
OIDC provider or service account annotation is needed.

### 1.1 Create the IAM role

```bash
cat > ebs-csi-trust.json <<'JSON'
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": { "Service": "pods.eks.amazonaws.com" },
    "Action": ["sts:AssumeRole", "sts:TagSession"]
  }]
}
JSON

aws iam create-role \
  --role-name terraform-cluster-ebs-csi \
  --assume-role-policy-document file://ebs-csi-trust.json

aws iam attach-role-policy \
  --role-name terraform-cluster-ebs-csi \
  --policy-arn arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy
```

### 1.2 Install the addon and link the role

```bash
aws eks create-addon \
  --region ap-south-1 \
  --cluster-name terraform-cluster \
  --addon-name aws-ebs-csi-driver \
  --pod-identity-associations serviceAccount=ebs-csi-controller-sa,roleArn=arn:aws:iam::010728188896:role/terraform-cluster-ebs-csi

aws eks wait addon-active --region ap-south-1 \
  --cluster-name terraform-cluster --addon-name aws-ebs-csi-driver
```

### 1.3 Create the StorageClass (run on the bastion)

```bash
kubectl apply -f ~/observability/storageclass.yaml
kubectl get storageclass            # ebs-aws (default)
kubectl get pods -n kube-system | grep ebs
```

Expected: `ebs-csi-controller` x2 and `ebs-csi-node` x2, all `Running`.

### 1.4 Verify Loki gets its volume

```bash
kubectl -n logging get pvc,pods     # PVC Bound, loki-0 Running 2/2
kubectl -n logging logs daemonset/fluent-bit --tail=20   # "no upstream connections" errors stop
```

**Terraform drift:** the IAM role and the `aws-ebs-csi-driver` addon are not in Terraform.
A future `terraform apply` will not remove them (it does not manage them), but if the
addon is ever added to `eks.tf`, import the existing one first
(`terraform import 'module.eks.aws_eks_addon.this["aws-ebs-csi-driver"]' terraform-cluster:aws-ebs-csi-driver`)
to avoid a conflict.

**Undo:**
```bash
aws eks delete-addon --region ap-south-1 --cluster-name terraform-cluster --addon-name aws-ebs-csi-driver
aws iam detach-role-policy --role-name terraform-cluster-ebs-csi --policy-arn arn:aws:iam::aws:policy/service-role/AmazonEBSCSIDriverPolicy
aws iam delete-role --role-name terraform-cluster-ebs-csi
```

---

## 2. Loki + Fluent Bit install (logging namespace)

```bash
cd ~/observability/helm-values
helm repo add grafana https://grafana.github.io/helm-charts
helm repo add fluent https://fluent.github.io/helm-charts && helm repo update
helm upgrade -i loki grafana/loki --version 7.7.0 -f loki-7.7.0.yaml -n logging --create-namespace
helm upgrade -i fluent-bit fluent/fluent-bit --version 0.58.3 -f fluent-bit-0.58.3.yaml -n logging
kubectl -n logging get pods
```

Do step 1 first, otherwise `loki-0` stays `Pending`.

---

## 3. Remove the old ELK stack (after Loki is confirmed working)

```bash
helm uninstall eck-kibana eck-beats eck-elasticsearch eck-operator -n logging
kubectl -n logging delete pvc -l elasticsearch.k8s.elastic.co/cluster-name   # deletes ES data
kubectl delete httproute kibana-route -n logging --ignore-not-found
kubectl delete targetgroupconfiguration kibana-tg-config -n logging --ignore-not-found
```

---

## 4. Pause / resume to save cost

Pause (nodes and bastion are the only parts that can be stopped; EKS control plane,
NAT gateway and ALB keep billing):

```bash
aws eks list-nodegroups --cluster-name terraform-cluster --region ap-south-1

aws eks update-nodegroup-config --cluster-name terraform-cluster --nodegroup-name <name> \
  --scaling-config minSize=0,maxSize=10,desiredSize=0 --region ap-south-1
aws ec2 stop-instances --instance-ids i-0a5c890f347e565eb --region ap-south-1
```

Resume:

```bash
aws eks update-nodegroup-config --cluster-name terraform-cluster --nodegroup-name <name> \
  --scaling-config minSize=2,maxSize=10,desiredSize=2 --region ap-south-1
aws ec2 start-instances --instance-ids i-0a5c890f347e565eb --region ap-south-1
```

The bastion gets a new public IP on start. `bastion-sg` allows SSH only from the IP that
ran `terraform apply` (plus anything in `extra_ssh_cidrs`); add the current IP if it changed.

---

## 5. Prometheus stack (monitoring namespace)

```bash
helm repo add prometheus-community https://prometheus-community.github.io/helm-charts && helm repo update
kubectl create namespace monitoring
# Alertmanager mounts this secret; without it the pod stays ContainerCreating.
# Put the real webhook URL in the command, never in Git.
kubectl create secret generic alertmanager-slack-webhook \
  --from-literal=slack-webhook-url="<SLACK_WEBHOOK_URL>" -n monitoring

cd ~/observability/helm-values
helm upgrade -i kube-prometheus-stack prometheus-community/kube-prometheus-stack \
  --version 81.6.3 -f kube-prom-stack-81.6.3.yaml -n monitoring --timeout 10m

cd ~/observability
kubectl apply -f target-grp-grafana.yaml -f target-grp-prometheus.yaml
kubectl apply -f HTTProute-grafana.yaml -f HTTProute-prometheus.yaml
```

Grafana password: `kubectl get secret -n monitoring -l app.kubernetes.io/component=admin-secret -o jsonpath="{.items[0].data.admin-password}" | base64 --decode; echo`

Notes:
- `kube-prom-stack-81.6.3.yaml` provisions the **Loki** Grafana data source and routes
  `Watchdog` / `InfoInhibitor` to a `null` receiver, so only real alerts reach Slack.
- The control-plane rules (etcd, controller-manager, scheduler, kube-proxy) are disabled,
  because EKS does not expose them and they would fire permanently.
- A Slack webhook pasted into chat or a ticket should be rotated.

**Helm "another operation is in progress"** (an upgrade was interrupted):
```bash
helm history kube-prometheus-stack -n monitoring        # find the pending-* revision
kubectl -n monitoring delete secret sh.helm.release.v1.kube-prometheus-stack.v<N>
# then re-run the helm upgrade (use tmux so a dropped SSH session cannot interrupt it)
```

---

## 6. Add a worker node / pod limit

The two `c7i-flex.large` nodes hit the per-node pod limit (about 29) and CPU requests.
Symptom: a DaemonSet pod (for example the Prometheus node-exporter) stays `Pending` with
`Too many pods`. A DaemonSet pod can only run on its own node, so the full node must be freed.

```bash
aws eks update-nodegroup-config --cluster-name terraform-cluster --nodegroup-name <name> \
  --scaling-config minSize=2,maxSize=10,desiredSize=3 --region ap-south-1
kubectl get nodes -w
```

Then move a few stateless pods off the full node by deleting them so the scheduler places
them on the new node (never `redis-cart`, StatefulSets with volumes, or DaemonSet pods):

```bash
kubectl get pods -A -o wide --field-selector spec.nodeName=<full-node>
kubectl -n boutique-app delete pod <stateless-pod> ...
```

`minSize` stays 2 so Terraform (`min_size = 2`) does not see drift. Scale back to 2 when
pausing. Longer term: VPC CNI prefix delegation (`ENABLE_PREFIX_DELEGATION=true`, then
replace the nodes) or larger instance types.

---

## Log

| Date | Change |
|---|---|
| 2026-11-28 | Imported ACM certificate for `*.albk8s.publicvm.com` (re-imported with the correct chain `ca.cer`) |
| 2026-11-28 | Added wildcard CNAME `*.albk8s.publicvm.com` -> ALB hostname |
| 2026-11-28 | Switched LB controller to `NLBGatewayAPI=false` (experimental CRDs not installed) |
| 2026-11-29 | IAM role `terraform-cluster-ebs-csi` + EKS addon `aws-ebs-csi-driver` (section 1) |
| 2026-11-29 | Applied `observability/storageclass.yaml` (`ebs-aws`) |
| 2026-11-29 | Installed Loki 7.7.0 and Fluent Bit 0.58.3 in `logging` (section 2) |
| 2026-11-29 | Installed kube-prometheus-stack 81.6.3 in `monitoring` (section 5) |
| 2026-11-29 | Scaled node group to 3 nodes (section 6) |
| TODO | Remove the old Elasticsearch / Kibana / Filebeat stack if installed (section 3) |
