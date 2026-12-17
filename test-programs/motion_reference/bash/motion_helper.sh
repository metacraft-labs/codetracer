# shellcheck shell=bash disable=SC2034  # RESULT is how a function hands back its value; the caller reads it
# The motion reference program's second file (corner case C11): a call that
# crosses files, so stepping into it must switch the editor's active file.

helper_scale() {          # @m:helper_def
	local scaled=$(($1 * 4)) # @m:helper_body
	RESULT=$scaled           # @m:helper_return
}
