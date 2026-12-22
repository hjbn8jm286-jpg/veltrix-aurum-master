"""Signing policy shared by the physical-device probe and call client."""

PROBE_BUNDLE = "com.veltrix.aurumiv.mirrorprobe"


def push_environment(profile, bundle):
    ent = profile["Entitlements"]
    prefix = profile["ApplicationIdentifierPrefix"][0]
    if bundle == PROBE_BUNDLE or ent["application-identifier"] != prefix + "." + bundle:
        return None
    env = ent.get("aps-environment")
    return env if env in ("development", "production") else None
