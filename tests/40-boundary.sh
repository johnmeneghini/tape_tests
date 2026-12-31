#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Edge-of-media and partition behaviour.

tt_register X01 boundary long "write to end of medium: ENOSPC (not EIO), EOT flag, filemark still writable"
t_X01() {
	local k id=90 rep
	layout_ensure_baseline
	k=$(layout_count)
	rep=${TT_EOM_REPEAT:-1000000}
	step "writing until the drive reports end of medium"
	tc write "$DEV" --src "$(data_file $id)" --bs "$TT_BS" --repeat "$rep" --pre eod
	check_eq "${R[errno_write]}" ENOSPC "write at end of medium fails with ENOSPC (${R[bytes]} bytes written)"
	check_eq "${R[eot_at_error]}" 1 "MTIOCGET in the writing fd reports EOT"
	# st_flush() still writes the filemark at close after -ENOSPC, so the
	# partial file is terminated; the extra weof then adds an empty file.
	expect_ok "weof in the early-warning zone" op "$DEV" weof 1
	layout_set_partial "$k" "$id" "$rep" "$TT_BS" partialfm
	layout_load; L_ID+=(-); L_ST+=(full); L_REP+=(1); L_BS+=("$TT_BS"); layout_save
	expect_ok "rewind" op "$DEV" rewind
	layout_verify "after filling the tape"
	layout_rewrite_at "$k" "$k"
	layout_verify "after trimming the tape again"
}

tt_register X02 boundary any "end-of-data read semantics (read_tape): after MTEOM, and after the last filemark"
t_X02() {
	layout_ensure_baseline
	# after MTEOM st knows it is at EOD: no data, straight to EIO
	expect_ok "eod" op "$DEV" eod
	tc read "$DEV" --bs "$TT_BS" --one
	check_eq "${R[errno]}:${R[bytes]}" "EIO:0" "read after MTEOM fails with EIO"
	check_status "$DEV" eod 1 "EOD flag"
	# reading across the last filemark: first blank check returns 0, then EIO
	expect_ok "rewind" op "$DEV" rewind
	expect_ok "fsf $((TT_NFILES - 1))" op "$DEV" fsf $((TT_NFILES - 1))
	tc read "$DEV" --bs "$TT_BS"
	check_eq "${R[errno]}" 0 "read the last file up to its filemark"
	tc read "$DEV" --bs "$TT_BS" --one
	check_eq "${R[errno]}:${R[bytes]}" "0:0" "first read after the last filemark returns 0 (EOD)"
	check_status "$DEV" eod 1 "EOD flag"
	tc read "$DEV" --bs "$TT_BS" --one
	check_eq "${R[errno]}:${R[bytes]}" "EIO:0" "next read past EOD fails with EIO"
	expect_ok "rewind" op "$DEV" rewind
}

tt_register X03 boundary partitions "reset while in partition 1: rewind returns to partition 1"
t_X03() {
	local id=80 f
	f=$(data_file $id)
	expect_ok "enable can-partitions" op "$DEV" setbool 0x400 || return
	expect_ok "rewind" op "$DEV" rewind
	tc op "$DEV" mkpart "${TT_PART1_SIZE:-1}"
	[[ ${R[errno]} == 0 ]] || skip_test "mkpart not supported by this drive/media (${R[errno]})"
	layout_dirty "tape re-partitioned"
	expect_ok "setpart 1" op "$DEV" setpart 1
	tc write "$DEV" --src "$f" --bs "$TT_BS" --pre rewind
	check_eq "${R[errno]}" 0 "write in partition 1"
	check_status "$DEV" partition 1 "MTIOCGET reports partition 1"
	reset_and_confirm lu "reset in partition 1" || return
	expect_ok "rewind" op "$DEV" rewind
	check_status "$DEV" partition 1 "st returned to the selected partition after reset+rewind"
	tc read "$DEV" --bs "$TT_BS" --expect "$f" --verify "$TT_VERIFY" --tape-block "$TT_BS"
	check_eq "${R[verify]}" equal "partition 1 data intact"
	expect_ok "setpart 0" op "$DEV" setpart 0
	expect_ok "rewind" op "$DEV" rewind
	expect_ok "back to one partition" op "$DEV" mkpart 0
	expect_ok "disable can-partitions" op "$DEV" clearbool 0x400
}

tt_register X04 boundary partitions "MTLOAD while in partition 1: st switches to partition 0, MTSETPART 1 switches back"
t_X04() {
	local id=81 f
	f=$(data_file $id)
	expect_ok "enable can-partitions" op "$DEV" setbool 0x400 || return
	expect_ok "rewind" op "$DEV" rewind
	tc op "$DEV" mkpart "${TT_PART1_SIZE:-1}"
	[[ ${R[errno]} == 0 ]] || skip_test "mkpart not supported by this drive/media (${R[errno]})"
	layout_dirty "tape re-partitioned"
	expect_ok "setpart 1" op "$DEV" setpart 1
	tc write "$DEV" --src "$f" --bs "$TT_BS" --pre rewind
	check_eq "${R[errno]}" 0 "write a file in partition 1"
	check_status "$DEV" partition 1 "MTIOCGET reports partition 1"
	# LOAD positions the medium at the beginning of partition 0.  Without a
	# new-medium unit attention st must still record that, or a later
	# MTSETPART 1 is taken as "already there" and I/O goes to partition 0.
	expect_ok "load (medium already loaded, no reset)" op "$DEV" load
	check_status "$DEV" partition 0 "MTIOCGET reports partition 0 after the load"
	expect_ok "setpart 1" op "$DEV" setpart 1
	tc read "$DEV" --bs "$TT_BS" --expect "$f" --verify "$TT_VERIFY" \
		--tape-block "$TT_BS" --pre rewind
	if [[ ${R[errno]} == 0 && ${R[bytes]:-0} -gt 0 ]]; then
		check_eq "${R[verify]}" equal "partition 1 data read after MTSETPART 1 (the switch happened)"
	else
		fail "no partition 1 data after MTSETPART 1 (errno=${R[errno]}, ${R[bytes]:-0} bytes): I/O went to the wrong partition"
	fi
	expect_ok "setpart 0" op "$DEV" setpart 0
	expect_ok "rewind" op "$DEV" rewind
	expect_ok "back to one partition" op "$DEV" mkpart 0
	expect_ok "disable can-partitions" op "$DEV" clearbool 0x400
}

tt_register X05 boundary partitions "write in partition 0, switch to 1, MTLOAD on the same fd: no filemark at BOT of partition 0"
t_X05() {
	local id=82 f
	f=$(data_file $id)
	expect_ok "enable can-partitions" op "$DEV" setbool 0x400 || return
	expect_ok "rewind" op "$DEV" rewind
	tc op "$DEV" mkpart "${TT_PART1_SIZE:-1}"
	[[ ${R[errno]} == 0 ]] || skip_test "mkpart not supported by this drive/media (${R[errno]})"
	layout_dirty "tape re-partitioned"
	tc write "$DEV" --src "$f" --bs "$TT_BS" --pre rewind
	check_eq "${R[errno]}" 0 "write a file in partition 0"
	# One open file: start writing in partition 0 (st state ST_WRITING),
	# switch to partition 1, MTLOAD, close.  If st moves to partition 0
	# after the load without resetting that partition's state, close
	# writes a filemark at the beginning of partition 0.
	# The switch must not go through an ioctl: st_ioctl() resets the rw
	# state of the current partition before switching (and writes a
	# filemark first for MTREW, MTOFFL, MTSEEK, MTBSF, MTBSFM).  A read()
	# or write() switches in rw_checks() and leaves the state of the
	# partition it leaves as it was.
	tc session "$DEV" --bs "$TT_BS" --step op:setpart:0 --step op:rewind \
		--step op:fsf:1 --step write:4 --step op:setpart:1 --step read \
		--step op:load
	note "session: ${R[step1_errno]} ${R[step2_errno]} ${R[step3_errno]} ${R[step4_errno]} ${R[step5_errno]} ${R[step6_errno]} ${R[step7_errno]} close=${R[errno_close]}"
	expect_ok "setpart 0" op "$DEV" setpart 0
	tc read "$DEV" --bs "$TT_BS" --expect "$f" --verify "$TT_VERIFY" \
		--tape-block "$TT_BS" --pre rewind
	if [[ ${R[errno]} == 0 && ${R[verify]} == equal ]]; then
		pass "partition 0 file intact after MTLOAD (no filemark written at BOT)"
	else
		fail "partition 0 file damaged after MTLOAD: errno=${R[errno]} ${R[bytes]:-0} bytes verify=${R[verify]} (filemark written at BOT?)"
	fi
	expect_ok "rewind" op "$DEV" rewind
	expect_ok "back to one partition" op "$DEV" mkpart 0
	expect_ok "disable can-partitions" op "$DEV" clearbool 0x400
}

# --------------------------------------------------------------------------
# X06, X07: fixed-block writes at the end of the medium.
#
# Both need to know exactly where the tape ends, so they use scsi_debug: one
# partition of 10000 blocks (TAPE_UNITS), the last one kept for end of data,
# and early warning when block 9980 is written.  They work in 512-byte blocks
# from block 9960.  MTIOCPOS then tells how many blocks really reached the
# tape, whatever write() returned.
# --------------------------------------------------------------------------
EOM_BS=512
EOM_START=9960		# below early warning, 39 blocks before the end
EOM_END=9999		# position when the tape is full

# _eom_session <session steps...>: run the steps in fixed-block mode, then put
# the drive back in variable mode.  Results of the session are in E[].
_eom_session() {
	local k args=()
	for k in "$@"; do args+=(--step "$k"); done
	layout_dirty "tape filled in fixed-block mode"
	tc session "$DEV" "${args[@]}"
	declare -gA E=()
	for k in "${!R[@]}"; do E[$k]=${R[$k]}; done
	expect_ok "rewind" op "$DEV" rewind
	expect_ok "setblk 0" op "$DEV" setblk 0
	[[ ${E[errno]} == 0 ]] || abort_test "cannot open $DEV (${E[errno]})"
}

tt_register X06 boundary sdebug "fixed blocks: overflow inside earlier buffered data is EIO, not a byte count"
t_X06() {
	local opts bufsz
	tc sysattr "$DEV" options
	opts=${R[value]:-0}
	(( (opts & 0x5) == 0x5 )) ||
		skip_test "needs the st options buffer-writes and read-ahead (options=$opts)"
	bufsz=$(cat $ST_DRV/fixed_buffer_size 2>/dev/null)
	[[ $bufsz == 32768 ]] ||
		skip_test "needs the default 32768-byte st fixed buffer (fixed_buffer_size=${bufsz:-?})"

	# st holds fixed-block writes in its buffer only without direct I/O.  A
	# read that is not a multiple of the block size turns direct I/O off for
	# the rest of this open (st_read()); whether the read itself succeeds
	# does not matter.
	#
	# 48 blocks are left in the 64-block st buffer.  The next write adds 16
	# of its 96 blocks and st writes the full buffer: 39 blocks fit, 25 do
	# not.  25 is more than the 16 of this write, so data that an earlier
	# write() acknowledged is lost, and nothing of this write is on tape.
	step "48 blocks buffered 39 blocks before the end of the tape, then a 96-block write"
	_eom_session op:rewind op:setblk:$EOM_BS rbytes:100 op:rewind \
		wbytes:$((EOM_START * EOM_BS)) tell \
		wbytes:$((48 * EOM_BS)) wbytes:$((96 * EOM_BS)) \
		wbytes:$EOM_BS tell

	check_eq "${E[step6_errno]}:${E[step6_block]}" "0:$EOM_START" "positioned at block $EOM_START" ||
		abort_test "not at the expected position, the rest of the test means nothing"
	check_eq "${E[step7_errno]}:${E[step7_bytes]}" "0:$((48 * EOM_BS))" "48 blocks accepted into the st buffer" ||
		abort_test "the write was not buffered, the rest of the test means nothing"
	check_eq "${E[step10_block]}" $EOM_END "tape is full: 39 of the 48 buffered blocks written, none of the next write"

	if [[ ${E[step8_errno]} == 0 ]]; then
		fail "write that lost buffered data returned ${E[step8_bytes]} bytes although none of them is on tape: st_write() subtracts do_count twice (needs the st_write() EOM residual fix, linux-scsi Dec 2026)"
	else
		check_eq "${E[step8_errno]}" EIO "write that lost buffered data fails with EIO"
	fi
	check_eq "${E[step9_errno]}" EIO "the next write fails with EIO too"
}

tt_register X07 boundary sdebug "fixed blocks: byte counts at early warning and end of tape match what is on tape"
t_X07() {
	local opts
	tc sysattr "$DEV" options
	opts=${R[value]:-0}
	# Without buffering every write() goes to the tape at once, with or
	# without direct I/O, so its return value can be compared with MTIOCPOS.
	expect_ok "buffer-writes off" op "$DEV" clearbool 0x1 || return
	step "write across early warning, then past the end of the tape"
	_eom_session op:rewind op:setblk:$EOM_BS \
		wbytes:$((EOM_START * EOM_BS)) tell \
		wbytes:$((24 * EOM_BS)) tell \
		wbytes:$EOM_BS tell \
		wbytes:$((40 * EOM_BS)) tell
	if (( opts & 0x1 )); then
		expect_ok "buffer-writes on" op "$DEV" setbool 0x1
	fi

	check_eq "${E[step4_errno]}:${E[step4_block]}" "0:$EOM_START" "positioned at block $EOM_START" ||
		abort_test "not at the expected position, the rest of the test means nothing"
	check_eq "${E[step5_errno]}:${E[step5_bytes]}" "0:$((24 * EOM_BS))" "write across early warning returns all 24 blocks"
	check_eq "${E[step6_block]}" $((EOM_START + 24)) "24 blocks are on tape"
	check_eq "${E[step7_errno]}" ENOSPC "the next write reports early warning (ENOSPC)"
	check_eq "${E[step8_block]}" $((EOM_START + 24)) "that write put nothing on tape"
	check_eq "${E[step9_errno]}:${E[step9_bytes]}" "0:$((15 * EOM_BS))" "40-block write with room for 15 returns 15 blocks"
	check_eq "${E[step10_block]}" $EOM_END "15 blocks are on tape"
}
