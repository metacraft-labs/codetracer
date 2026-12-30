#!/usr/bin/env bash
# The four licensing sign-in values a released `ct` carries, taken from the
# environment of the release step (src/ct/identity/licensing_defaults.nim says
# what they are; they are public identifiers).
#
# Sourced: `licensing_values` sets the array LICENSING_VALUES to nim's flags.
# Run: checks the settings and says what a build would carry.
#
# With CT_REQUIRE_LICENSING_DEFAULTS=true, as for a real release, a missing
# value is an error. Otherwise all four may be missing. Some of them is always
# an error: a client id and an audience mean nothing at another issuer. Values
# that are set are checked by the compiler, in a dry run as in a release.

licensing_values() {
	LICENSING_VALUES=()
	local missing=() pair name value
	for pair in Issuer:ISSUER ClientId:CLIENT_ID Audience:AUDIENCE Server:SERVER; do
		name="CT_LICENSING_${pair#*:}"
		value="${!name:-}"
		if [ -n "$value" ]; then
			LICENSING_VALUES+=("-d:ctLicensing${pair%%:*}=$value")
		else
			missing+=("$name")
		fi
	done
	if [ "${CT_REQUIRE_LICENSING_DEFAULTS:-}" != true ] && [ "${#missing[@]}" -eq 4 ]; then
		return 0
	fi
	if [ "${#missing[@]}" -gt 0 ]; then
		echo "error: licensing sign-in values missing: ${missing[*]}" >&2
		return 1
	fi
	LICENSING_VALUES+=("-d:ctRequireLicensingDefaults")
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	set -euo pipefail
	licensing_values
	if [ "${#LICENSING_VALUES[@]}" -eq 0 ]; then
		echo "No licensing sign-in values: plain 'ct login' of this build needs the --licensing-* options. A release is refused without them."
	else
		printf '%s\n' "${LICENSING_VALUES[@]}"
	fi
fi
