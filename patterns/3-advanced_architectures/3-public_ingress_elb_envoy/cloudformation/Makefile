# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
.PHONY: deploy check-params certificates renew-certificates deploy-common deploy-identity deploy-network deploy-backends deploy-broker deploy-proxy undeploy

REGION ?= eu-west-1
IDENTIFIER ?= public-ingress
STACK_PREFIX ?= vpclattice-$(IDENTIFIER)
# Required: the domain the pattern serves, its public hosted zone, and an ACM certificate that covers *.<DOMAIN_NAME>
DOMAIN_NAME ?=
PUBLIC_HOSTED_ZONE_ID ?=
CERTIFICATE_ARN ?=
# IPv4 ranges allowed to reach the proxy listeners, comma-separated
CLIENT_CIDR_BLOCKS ?= 0.0.0.0/0
BROKER_INSTANCE_TYPE ?= t4g.micro
# Eclipse Mosquitto image in Amazon ECR Public, without the registry, pinned by tag and digest (Mosquitto 2.1 or later)
BROKER_IMAGE = docker/library/eclipse-mosquitto:2.1.4-alpine@sha256:fa12172a051310efe5bcb7a6a11b77bd5faacb82cbacd7742aa758bf024fd8e4
# SPIFFE trust domain and test workloads (billing: orders, payments and MQTT; reporting: orders only)
TRUST_DOMAIN = example.org
WORKLOADS = billing reporting
MQTT_SPIFFE_IDS = spiffe://$(TRUST_DOMAIN)/ns/prod/sa/billing
APPLICATION = ../application
BUILD_DIR = .build

# Read a stack output: $(call output,<stack-suffix>,<OutputKey>)
output = $(shell aws cloudformation describe-stacks --stack-name $(STACK_PREFIX)-$(1) --query 'Stacks[0].Outputs[?OutputKey == `$(2)`].OutputValue' --output text --region $(REGION))
# The registry of the ECR pull through cache, in this account and Region
REGISTRY = $(shell aws sts get-caller-identity --query Account --output text).dkr.ecr.$(REGION).amazonaws.com
# The templates in ../application have plain placeholders only: envsubst fills in exactly these, and leaves any other $
USER_DATA_VARS = $${region} $${registry} $${image}
ENVOY_VARS = $${certificate_arn} $${domain_name} $${region} $${trust_domain} $${spiffe_bundle} $${amazon_root_cas} \
	$${cognito_issuer} $${cognito_client_id} $${caller_identity_lua} $${mqtt_principals} $${mqtt_domain_name}
# A file as a one-line JSON string, without leading or trailing whitespace and ending in one newline (as Terraform passes it)
json_text = jq -Rs 'sub("^\\s+"; "") | sub("\\s+$$"; "") + "\n"' < $(1)

deploy: check-params certificates deploy-common deploy-identity deploy-network deploy-backends deploy-broker deploy-proxy

check-params:
	@test -n "$(DOMAIN_NAME)" -a -n "$(PUBLIC_HOSTED_ZONE_ID)" -a -n "$(CERTIFICATE_ARN)" || { echo "Set DOMAIN_NAME, PUBLIC_HOSTED_ZONE_ID and CERTIFICATE_ARN (make deploy DOMAIN_NAME=edge.example.com PUBLIC_HOSTED_ZONE_ID=Z... CERTIFICATE_ARN=arn:aws:acm:...)"; exit 1; }

# ---------- TEST CERTIFICATES (SPIFFE) ----------
# A local CA (30 days) that issues X.509 SVIDs (24 hours) to the test workloads, in .build/. Its key stays on this
# machine: test use only. In production the bundle comes from your SPIFFE issuer (for example SPIRE).
certificates: $(BUILD_DIR)/ca.pem $(foreach w,$(WORKLOADS),$(BUILD_DIR)/$(w).pem)

# Signs new workload certificates with the same CA, so nothing needs redeploying
renew-certificates:
	rm -f $(foreach w,$(WORKLOADS),$(BUILD_DIR)/$(w).pem)
	$(MAKE) certificates

$(BUILD_DIR)/ca.pem:
	mkdir -p $(BUILD_DIR)
	openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 30 -keyout $(BUILD_DIR)/ca-key.pem -out $@ \
		-subj "/O=$(IDENTIFIER)/CN=SPIFFE test CA $(TRUST_DOMAIN)" -addext "basicConstraints=critical,CA:true" -addext "keyUsage=critical,keyCertSign,cRLSign"

# The workload's SPIFFE ID in the URI SAN, for client authentication only
$(BUILD_DIR)/%.pem: $(BUILD_DIR)/ca.pem
	printf 'subjectAltName=URI:spiffe://$(TRUST_DOMAIN)/ns/prod/sa/$*\nkeyUsage=critical,digitalSignature\nextendedKeyUsage=clientAuth\n' > $(BUILD_DIR)/$*.ext
	openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -keyout $(BUILD_DIR)/$*-key.pem -subj "/CN=$*" -out $(BUILD_DIR)/$*.csr
	openssl x509 -req -days 1 -in $(BUILD_DIR)/$*.csr -CA $< -CAkey $(BUILD_DIR)/ca-key.pem -extfile $(BUILD_DIR)/$*.ext -out $@
	rm -f $(BUILD_DIR)/$*.csr $(BUILD_DIR)/$*.ext

# Trust anchors of the proxy's upstream TLS connections (VPC Lattice services with ACM certificates, Amazon Cognito JWKS)
$(BUILD_DIR)/amazon-root-cas.pem:
	mkdir -p $(BUILD_DIR)
	for i in 1 2 3 4; do curl -fsS https://www.amazontrust.com/repository/AmazonRootCA$$i.pem || exit 1; [ $$i = 4 ] || echo; done > $@.tmp
	grep -c "BEGIN CERTIFICATE" $@.tmp | grep -qx 4 && mv $@.tmp $@

# ---------- COMMON ITEMS (BUCKET AND ROLES) ----------
deploy-common:
	aws cloudformation deploy --stack-name $(STACK_PREFIX)-common --template-file common.yaml --capabilities CAPABILITY_NAMED_IAM --no-fail-on-empty-changeset --region $(REGION) \
		--parameter-overrides Identifier=$(IDENTIFIER)

# ---------- IDENTITIES (IAM ROLES ANYWHERE AND AMAZON COGNITO) ----------
deploy-identity: certificates
	aws cloudformation deploy --stack-name $(STACK_PREFIX)-identity --template-file identity.yaml --capabilities CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND --no-fail-on-empty-changeset --region $(REGION) \
		--parameter-overrides Identifier=$(IDENTIFIER) TrustDomain=$(TRUST_DOMAIN) SpiffeCaCertificate="$$(cat $(BUILD_DIR)/ca.pem)"

# ---------- SERVICE NETWORK AND INGRESS VPC ----------
deploy-network: check-params
	aws cloudformation deploy --stack-name $(STACK_PREFIX)-network --template-file network.yaml --capabilities CAPABILITY_AUTO_EXPAND --no-fail-on-empty-changeset --region $(REGION) \
		--parameter-overrides Identifier=$(IDENTIFIER) DomainName=$(DOMAIN_NAME) ClientCidrBlocks=$(CLIENT_CIDR_BLOCKS)

# ---------- BACKENDS (HTTPS): ORDERS AND PAYMENTS ----------
deploy-backends: BUCKET = $(call output,common,ArtifactsBucket)
deploy-backends: check-params
	mkdir -p $(BUILD_DIR)
	aws cloudformation package --template-file backends.yaml --s3-bucket $(BUCKET) --output-template-file $(BUILD_DIR)/backends.yaml --region $(REGION)
	aws cloudformation deploy --stack-name $(STACK_PREFIX)-backends --template-file $(BUILD_DIR)/backends.yaml --capabilities CAPABILITY_AUTO_EXPAND --no-fail-on-empty-changeset --region $(REGION) \
		--parameter-overrides Identifier=$(IDENTIFIER) DomainName=$(DOMAIN_NAME) CertificateArn=$(CERTIFICATE_ARN) \
		ServiceNetworkId=$(call output,network,ServiceNetworkId) PrivateHostedZoneId=$(call output,network,PrivateHostedZoneId) \
		LambdaRoleArn=$(call output,common,LambdaRoleArn) \
		WorkloadBillingRoleArn=$(call output,identity,WorkloadbillingRoleArn) \
		WorkloadReportingRoleArn=$(call output,identity,WorkloadreportingRoleArn) \
		UsersRoleArn=$(call output,identity,UsersRoleArn)

# ---------- BACKEND (TCP): MQTT BROKER ----------
# The user data is ../application/broker/user_data.sh.tpl, rendered with the image's address in the pull through cache
deploy-broker: REGISTRY_HOST = $(REGISTRY)
deploy-broker: S3_PREFIX_LIST = $(shell aws ec2 describe-managed-prefix-lists --filters Name=prefix-list-name,Values=com.amazonaws.$(REGION).s3 --query 'PrefixLists[0].PrefixListId' --output text --region $(REGION))
deploy-broker: BUCKET = $(call output,common,ArtifactsBucket)
deploy-broker: check-params
	mkdir -p $(BUILD_DIR)
	region=$(REGION) registry=$(REGISTRY_HOST) image=$(REGISTRY_HOST)/$(IDENTIFIER)-ecr-public/$(BROKER_IMAGE) \
		envsubst '$(USER_DATA_VARS)' < $(APPLICATION)/broker/user_data.sh.tpl | base64 | tr -d '\n' > $(BUILD_DIR)/user_data.b64
	rm -rf $(BUILD_DIR)/domain_verification
	python3 -m pip install --quiet --disable-pip-version-check --no-compile --target $(BUILD_DIR)/domain_verification -r domain_verification/requirements.txt
	cp domain_verification/index.py $(BUILD_DIR)/domain_verification/
	aws cloudformation package --template-file broker.yaml --s3-bucket $(BUCKET) --output-template-file $(BUILD_DIR)/broker.yaml --region $(REGION)
	aws cloudformation deploy --stack-name $(STACK_PREFIX)-broker --template-file $(BUILD_DIR)/broker.yaml --capabilities CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND --no-fail-on-empty-changeset --region $(REGION) \
		--parameter-overrides Identifier=$(IDENTIFIER) DomainName=$(DOMAIN_NAME) PublicHostedZoneId=$(PUBLIC_HOSTED_ZONE_ID) CertificateArn=$(CERTIFICATE_ARN) \
		ServiceNetworkId=$(call output,network,ServiceNetworkId) BrokerInstanceProfile=$(call output,common,BrokerInstanceProfile) \
		BrokerInstanceType=$(BROKER_INSTANCE_TYPE) BrokerImage=$(BROKER_IMAGE) BrokerUserData=$$(cat $(BUILD_DIR)/user_data.b64) S3PrefixListId=$(S3_PREFIX_LIST)

# ---------- ELB FOR ENVOY PROXY ----------
# The proxy starts with ../application/envoy/bootstrap.yaml: a listener can only name the certificate once it is
# associated. The stack's ProxyConfiguration custom resource then loads ../application/envoy/envoy.yaml.tpl, rendered
# here with this deployment's values and uploaded under a key that changes with its content.
deploy-proxy: BUCKET = $(call output,common,ArtifactsBucket)
deploy-proxy: ISSUER = $(call output,identity,Issuer)
deploy-proxy: check-params certificates $(BUILD_DIR)/amazon-root-cas.pem
	certificate_arn=$(CERTIFICATE_ARN) domain_name=$(DOMAIN_NAME) region=$(REGION) trust_domain=$(TRUST_DOMAIN) \
	cognito_issuer=https://$(patsubst https://%,%,$(ISSUER)) cognito_client_id=$(call output,identity,ClientId) mqtt_domain_name=mqtt.$(DOMAIN_NAME) \
	spiffe_bundle="$$($(call json_text,$(BUILD_DIR)/ca.pem))" amazon_root_cas="$$($(call json_text,$(BUILD_DIR)/amazon-root-cas.pem))" \
	caller_identity_lua="$$($(call json_text,$(APPLICATION)/envoy/caller_identity.lua))" \
	mqtt_principals="$$(printf '%s\n' $(MQTT_SPIFFE_IDS) | jq -Rnc '[inputs | select(length > 0) | {authenticated: {principal_name: {exact: .}}}]')" \
		envsubst '$(ENVOY_VARS)' < $(APPLICATION)/envoy/envoy.yaml.tpl > $(BUILD_DIR)/envoy.yaml
	rm -rf $(BUILD_DIR)/proxy_configuration
	python3 -m pip install --quiet --disable-pip-version-check --no-compile --target $(BUILD_DIR)/proxy_configuration -r proxy_configuration/requirements.txt
	cp proxy_configuration/index.py $(BUILD_DIR)/proxy_configuration/
	aws cloudformation package --template-file proxy.yaml --s3-bucket $(BUCKET) --output-template-file $(BUILD_DIR)/proxy.yaml --region $(REGION)
	KEY=envoy/$$(openssl dgst -sha256 -r $(BUILD_DIR)/envoy.yaml | cut -c1-64).yaml && \
	aws s3 cp $(BUILD_DIR)/envoy.yaml s3://$(BUCKET)/$$KEY --region $(REGION) && \
	aws cloudformation deploy --stack-name $(STACK_PREFIX)-proxy --template-file $(BUILD_DIR)/proxy.yaml --capabilities CAPABILITY_NAMED_IAM CAPABILITY_AUTO_EXPAND --no-fail-on-empty-changeset --region $(REGION) \
		--parameter-overrides Identifier=$(IDENTIFIER) DomainName=$(DOMAIN_NAME) PublicHostedZoneId=$(PUBLIC_HOSTED_ZONE_ID) CertificateArn=$(CERTIFICATE_ARN) \
		ProxyRoleArn=$(call output,common,ProxyRoleArn) IngressSubnets=$(call output,network,IngressSubnets) \
		ProxySecurityGroupId=$(call output,network,ProxySecurityGroupId) BootstrapConfiguration=$$(base64 < $(APPLICATION)/envoy/bootstrap.yaml | tr -d '\n') \
		ConfigurationBucket=$(BUCKET) ConfigurationKey=$$KEY

# ---------- CLEANUP ----------
# Reverse order: the proxy, the backends, the network, the identities, then the bucket and roles. .build/ keeps the test CA.
undeploy: BUCKET = $(call output,common,ArtifactsBucket)
undeploy:
	aws cloudformation delete-stack --stack-name $(STACK_PREFIX)-proxy --region $(REGION)
	aws cloudformation wait stack-delete-complete --stack-name $(STACK_PREFIX)-proxy --region $(REGION)
	aws cloudformation delete-stack --stack-name $(STACK_PREFIX)-broker --region $(REGION)
	aws cloudformation delete-stack --stack-name $(STACK_PREFIX)-backends --region $(REGION)
	aws cloudformation wait stack-delete-complete --stack-name $(STACK_PREFIX)-broker --region $(REGION)
	aws cloudformation wait stack-delete-complete --stack-name $(STACK_PREFIX)-backends --region $(REGION)
	aws cloudformation delete-stack --stack-name $(STACK_PREFIX)-network --region $(REGION)
	aws cloudformation delete-stack --stack-name $(STACK_PREFIX)-identity --region $(REGION)
	aws cloudformation wait stack-delete-complete --stack-name $(STACK_PREFIX)-network --region $(REGION)
	aws cloudformation wait stack-delete-complete --stack-name $(STACK_PREFIX)-identity --region $(REGION)
	[ -z "$(BUCKET)" ] || aws s3 rm s3://$(BUCKET) --recursive --region $(REGION)
	aws cloudformation delete-stack --stack-name $(STACK_PREFIX)-common --region $(REGION)
	aws cloudformation wait stack-delete-complete --stack-name $(STACK_PREFIX)-common --region $(REGION)
