# Amazon VPC Lattice Blueprints - Advanced Architectures

## Overview

This section demonstrates advanced Amazon VPC Lattice patterns that go beyond standard service-to-service connectivity, addressing enterprise scenarios where VPC Lattice solves more complex networking challenges.

**Use this section to**:

- Explore practical applications of VPC Lattice beyond basic service connectivity.
- Learn implementation patterns for complex enterprise requirements.
- Understand how to adapt VPC Lattice to unique architectural needs.

> **Note**: These patterns assume familiarity with VPC Lattice basics. If you're new to VPC Lattice, start with [Simple Architectures](../1-simple_architectures/) and [Multi-Account Patterns](../2-multi_account/).

## Architecture Patterns

| Pattern | Description | IaC Support |
|---------|-------------|-------------|
| [1. Centralized VPC Endpoints](./1-centralized_vpc_endpoints/) | Centralize interface VPC endpoints in a shared VPC and reach them from consumer VPCs through VPC Lattice VPC Resources | CloudFormation, Terraform |
| [2. Network Segment Access with Tunnel Endpoints](./2-network_segment_tunnel_endpoint/) | Share a whole network segment (CIDR ranges) as a CIDR-type resource configuration and reach it through a Tunnel VPC endpoint, with GENEVE on the consumer | CloudFormation, Terraform |
| [3. Public Ingress with ELB for Envoy](./3-public_ingress_elb_envoy/) | Reach VPC Lattice services and VPC resources from the internet through an ELB for Envoy proxy that authenticates workloads and users | CloudFormation, Terraform |

## Next Steps

After exploring these advanced architectures, check the [Auth Policies & SigV4 toolkit](../4-auth_policies/) for adding identity-based access control (SigV4 + restrictive auth policies) to any pattern (using VPC Lattice services).
