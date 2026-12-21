# OPERA build inputs

Local snapshot for the private AURUM IV project. The bridge package comes from Veltrix-Puritas (aurum-unitas/tools/prisma_opera_bridge). Its relative Cargo path points to the adjacent prisma-core from Veltrix-Universalis. The implementation sources were copied unchanged. The bridge lockfile controls the dependency versions. No sibling checkout or precompiled host bridge is needed.

This is an internal test integration. The bridge creates test-policy containers. Do not use it for production data. Native VOS and external federation systems are separate integration environments.
