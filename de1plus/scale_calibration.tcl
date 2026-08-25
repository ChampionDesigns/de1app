package provide de1_scale_calibration 1.0

########################################################################
# scale_calibration.tcl — Bengle integrated scale calibration wizard
#
# Drives the 7-step calibration procedure via MMR commands:
#   ScaleCalCmd    (W)  0x803880  — start a calibration step
#   ScaleCalState  (R)  0x803884  — poll progress
#   ScaleCalWeight (RW) 0x803888  — set/read known weight (grams*10)
#   ScaleTare      (W)  0x80388C  — instant tare
#
# The UI lives on the "calibrate4" page. This file provides the
# ::scale_cal namespace with state management and MMR interaction.
########################################################################

namespace eval ::scale_cal {

	# --- Wizard step (1-7) ---
	variable step 1

	# --- Firmware state from last ScaleCalState poll ---
	variable fw_step      0   ;# 0=idle,1=zeroing,2=latching,4=taring,5=complete,6=error
	variable fw_status    255 ;# E_CalStatus low byte (255 = none/in-progress)
	variable fw_substate  0   ;# 0=settling,1=averaging,2=done,3=error
	variable fw_remaining 0   ;# seconds remaining in current phase
	variable fw_cell      -1  ;# detected cell: 0=left, 1=right, -1=none
	                          ;# wire nibble is 0=none, 1=cell A, 2=cell B

	# --- Calibration tracking ---
	variable CAL_WEIGHT_MIN_G 1.0
	variable CAL_WEIGHT_MAX_G 10000.0
	variable cal_weight       200.0  ;# known weight in grams (validated)
	variable cal_weight_entry "200.0" ;# user entry field (string, validated on focus-out)
	variable cal_weight_readback 0   ;# read-back from firmware
	variable cells_done       {}     ;# list of cells calibrated so far (0 and/or 1)
	variable poll_after_id    ""     ;# after ID for polling timer
	variable busy             0      ;# 1 while a measurement is running

	# --- UI status text (bound via textvariable) ---
	variable status_text   ""
	variable progress_pct  0
	variable weight_display ""
	variable weight_error   ""
	variable error_colour   "#4CAF50"  ;# green/yellow/red

	# ======================================================================
	# Public API
	# ======================================================================

	# Called when navigating to calibrate4
	proc enter_page {} {
		variable step
		variable cells_done
		variable busy
		variable cal_weight
		variable cal_weight_entry
		set step 1
		set cells_done {}
		set busy 0
		set cal_weight_entry [format "%.1f" $cal_weight]
		update_status_for_step
	}

	# Called when leaving calibrate4 (Ok button or page navigation)
	proc abort_if_running {} {
		variable busy
		variable poll_after_id
		if {$busy} {
			# Send abort command
			mmr_write "ScaleCalCmd abort" "803880" "04" [long32_to_little_endian_hex 0]
			set busy 0
		}
		stop_polling
	}

	# ======================================================================
	# Step navigation
	# ======================================================================

	proc next_step {} {
		variable step
		variable busy
		if {$busy} return
		incr step
		if {$step > 7} { set step 7 }
		update_status_for_step
	}

	proc prev_step {} {
		variable step
		variable busy
		if {$busy} return
		incr step -1
		if {$step < 1} { set step 1 }
		update_status_for_step
	}

	proc go_to_step {n} {
		variable step
		variable busy
		if {$busy} return
		set step $n
		update_status_for_step
	}

	# ======================================================================
	# Step actions
	# ======================================================================

	# Step 2: Start precision zero
	proc start_zero {} {
		variable busy
		variable fw_step
		set busy 1
		set fw_step 0
		update_status "Zeroing load cells..."
		mmr_write "ScaleCalCmd zero" "803880" "04" [long32_to_little_endian_hex 1]
		start_polling
	}

	# Step 3/4: Start weight calibration (auto-detect cell)
	proc start_weight_cal {} {
		variable busy
		variable cal_weight
		variable fw_step
		set busy 1
		set fw_step 0

		# Write the known weight first (grams * 10)
		set weight_val [expr {int($cal_weight * 10)}]
		mmr_write "ScaleCalWeight $cal_weight" "803888" "04" [long32_to_little_endian_hex $weight_val]

		# Small delay then start calibration
		after 200 {
			::scale_cal::update_status "Calibrating..."
			mmr_write "ScaleCalCmd weight_cal" "803880" "04" [long32_to_little_endian_hex 2]
			::scale_cal::start_polling
		}
	}

	# Step 6: Instant tare. Polls for the firmware's own completion rather
	# than assuming success one second after the write.
	proc do_tare {} {
		variable busy
		variable fw_step
		set busy 1
		set fw_step 0
		set_bengle_scale_tare
		update_status "Taring..."
		start_polling
	}

	# Step 7: Start live weight display
	proc start_verify {} {
		variable poll_after_id
		update_verify_display
	}

	# ======================================================================
	# Polling
	# ======================================================================

	proc start_polling {} {
		variable poll_after_id
		stop_polling
		poll_once
	}

	proc stop_polling {} {
		variable poll_after_id
		if {$poll_after_id ne ""} {
			after cancel $poll_after_id
			set poll_after_id ""
		}
	}

	proc poll_once {} {
		variable poll_after_id
		mmr_read "ScaleCalState" "803884" "00"
		set poll_after_id [after 1000 ::scale_cal::poll_once]
	}

	# Called from the MMR read handler in de1_comms.tcl
	proc on_state_read {raw} {
		variable fw_step
		variable fw_substate
		variable fw_remaining
		variable fw_cell
		variable busy
		variable step
		variable cells_done

		variable fw_status
		set fw_step      [expr {($raw >> 24) & 0xFF}]
		# SubState byte: phase in the low nibble, auto-detected cell in the
		# high nibble (0 = none, 1 = cell A/left, 2 = cell B/right).
		set fw_substate  [expr {($raw >> 16) & 0x0F}]
		set cell_nibble  [expr {($raw >> 20) & 0x0F}]
		set fw_cell      [expr {$cell_nibble == 0 ? -1 : $cell_nibble - 1}]
		set fw_remaining [expr {($raw >> 8) & 0xFF}]
		set fw_status    [expr {$raw & 0xFF}]

		# Update progress display.
		# Firmware step values are 0 idle, 1 zeroing, 2 latching, 4 taring,
		# 5 complete, 6 error. There is no step 3 -- an earlier version of
		# this file polled for one. Matches ScaleCalibrationStep in
		# decentespresso/decaid.
		if {$fw_step == 1 || $fw_step == 2 || $fw_step == 4} {
			# Active measurement
			set total_seconds 15
			set elapsed [expr {$total_seconds - $fw_remaining}]
			variable progress_pct
			set progress_pct [expr {int(100.0 * $elapsed / $total_seconds)}]

			if {$fw_substate == 0} {
				update_status "Settling... ${fw_remaining}s"
			} elseif {$fw_substate == 1} {
				update_status "Averaging... ${fw_remaining}s"
			}
		} elseif {$fw_step == 5} {
			# Complete
			stop_polling
			set busy 0
			variable progress_pct
			set progress_pct 100

			if {$step == 2} {
				# Zero complete
				update_status "Zero complete!"
				after 1500 [list ::scale_cal::next_step]
			} elseif {$step == 6} {
				# Tare complete -- confirmed by the firmware rather than
				# assumed one second after the write.
				update_status "Tared!"
				after 1500 [list ::scale_cal::next_step]
			} elseif {$step == 3 || $step == 4} {
				# Weight cal complete — track which cell was done
				if {$fw_cell == 0} {
					update_status "Left cell calibrated!"
				} elseif {$fw_cell == 1} {
					update_status "Right cell calibrated!"
				}
				if {$fw_cell ni $cells_done} {
					lappend cells_done $fw_cell
				}
				after 1500 [list ::scale_cal::next_step]
			}
		} elseif {$fw_step == 6} {
			# Error — the low byte carries the firmware's reject reason.
			stop_polling
			set busy 0
			# Codes match ScaleCalibrationStatus in decentespresso/decaid.
			switch -- $fw_status {
				1       { update_status "Error: calibration incomplete. Start again from the zero step." }
				2       { update_status "Error: zero the cells first." }
				3       { update_status "Error: reading drifted. Keep everything still and retry." }
				4       { update_status "Error: weight value implausible. Check the entered weight." }
				5       { update_status "Error: cell reading implausible. Check the weight and placement." }
				6       { update_status "Error: cells too alike to separate. Place the weight further to one side." }
				7       { update_status "Error: reading out of range. Check the load cell wiring." }
				8       { update_status "Error: weight not on a single cell. Remove the platform and retry." }
				default { update_status "Error! Check weight placement and retry." }
			}
		}
	}

	# ======================================================================
	# Verify step — live weight display
	# ======================================================================

	proc update_verify_display {} {
		variable cal_weight
		variable weight_display
		variable weight_error
		variable error_colour
		variable poll_after_id

		# Read weight from integrated scale
		set w [ifexists ::de1(integrated_scale_weight)]
		if {$w eq ""} { set w 0.0 }

		set weight_display [format "%.1fg" $w]
		set err [expr {$w - $cal_weight}]
		set weight_error [format "%+.1fg (%.1f%%)" $err [expr {abs($err) / $cal_weight * 100.0}]]

		if {abs($err) <= 1.0} {
			set error_colour "#4CAF50"  ;# green
		} elseif {abs($err) <= 5.0} {
			set error_colour "#FF9800"  ;# yellow/orange
		} else {
			set error_colour "#F44336"  ;# red
		}

		# Keep updating at ~2 Hz
		set poll_after_id [after 500 ::scale_cal::update_verify_display]
	}

	# ======================================================================
	# UI helpers
	# ======================================================================

	proc update_status {msg} {
		variable status_text
		set status_text $msg
	}

	proc update_status_for_step {} {
		variable step
		variable progress_pct
		variable status_text
		set progress_pct 0

		switch -- $step {
			1 { set status_text "Remove the drip tray platform and drip tray." }
			2 { set status_text "Keep the scale area clear. Press Start to zero." }
			3 { set status_text "Place weight directly on EITHER bare cell. Press Start." }
			4 { set status_text "Move weight to the OTHER cell. Press Start." }
			5 { set status_text "Replace the drip tray and platform." }
			6 { set status_text "Taring with empty platform..." }
			7 {
				set status_text "Place weight on platform to verify."
				start_verify
			}
		}
	}

	# Return the step title for the UI
	proc step_title {} {
		variable step
		switch -- $step {
			1 { return "Remove Platform" }
			2 { return "Zero Load Cells" }
			3 { return "Calibrate First Cell" }
			4 { return "Calibrate Second Cell" }
			5 { return "Replace Platform" }
			6 { return "Tare" }
			7 { return "Verify" }
		}
	}

	# Is the current step an action step needing a "Start" button?
	proc step_needs_start {} {
		variable step
		return [expr {$step == 2 || $step == 3 || $step == 4}]
	}

	# Is the current step a "Done, Next" step?
	proc step_needs_done {} {
		variable step
		return [expr {$step == 1 || $step == 5}]
	}

	# Handle the main action button press
	proc action_button_pressed {} {
		variable step
		variable busy
		if {$busy} return

		switch -- $step {
			1 { next_step }
			2 { start_zero }
			3 { start_weight_cal }
			4 { start_weight_cal }
			5 { next_step; do_tare }
			6 { do_tare }
			7 { }
		}
	}

	# Handle retry after error
	proc retry {} {
		variable step
		switch -- $step {
			2 { start_zero }
			3 { start_weight_cal }
			4 { start_weight_cal }
		}
	}

	# Restart entire calibration
	proc recalibrate {} {
		stop_polling
		enter_page
	}

	# Validate and apply the user-entered calibration weight
	proc validate_weight {} {
		variable cal_weight_entry
		variable cal_weight

		# Strip whitespace and trailing 'g' if user typed it
		set entry [string trim $cal_weight_entry]
		set entry [string trimright $entry "gG"]
		set entry [string trim $entry]

		# Bounds match ScaleCalibrationCapability in decentespresso/decaid
		# and the reaprime skins: 1 g to 10 kg. Without an upper bound a
		# mistyped entry is sent to the firmware as a real reference mass.
		if {[string is double -strict $entry]
			&& $entry >= $::scale_cal::CAL_WEIGHT_MIN_G
			&& $entry <= $::scale_cal::CAL_WEIGHT_MAX_G} {
			set cal_weight [expr {double($entry)}]
			set cal_weight_entry [format "%.1f" $cal_weight]
		} else {
			# Revert to current valid value
			set cal_weight_entry [format "%.1f" $cal_weight]
		}
	}

}
