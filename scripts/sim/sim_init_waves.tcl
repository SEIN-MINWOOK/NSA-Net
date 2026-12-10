# sim_init_waves.tcl - Vivado behavioral simulation of nspuf_init_tb with a small, readable waveform
# Usage (Vivado Tcl console, project open):
#   source <package>/scripts/sim/sim_init_waves.tcl   (project from project/create_project.tcl)
set root [file normalize [file join [file dirname [info script]] ../..]]
set tb   $root/tb/nspuf_init_tb.v

# 0) close a running simulation, if any
catch {close_sim -force}

# 1) testbench into the simulation fileset (RTL comes from the design sources)
if {[llength [get_files -quiet $tb]] == 0} { add_files -fileset sim_1 -norecurse $tb }
set_property top nspuf_init_tb [get_filesets sim_1]
set_property top_lib xil_defaultlib [get_filesets sim_1]
set_property -name {xsim.simulate.runtime} -value {0ns} -objects [get_filesets sim_1]
set_property -name {xsim.simulate.log_all_signals} -value {false} -objects [get_filesets sim_1]
update_compile_order -fileset sim_1

# 2) compile + elaborate + open
launch_simulation

# 3) only the signals we need
catch {remove_wave [get_waves *]}
set T /nspuf_init_tb
add_wave                 $T/clk
add_wave -radix unsigned $T/case_no
add_wave -radix ascii    $T/stage
add_wave -radix ascii    $T/verdict
add_wave -radix unsigned $T/claim
add_wave -radix unsigned $T/argmax
add_wave                 $T/s_claim_real
add_wave                 $T/s_best_real
add_wave                 $T/tau_real
add_wave                 $T/start
add_wave                 $T/done
add_wave                 $T/accept
add_wave                 $T/in_we
# optional (uncomment): 29 template scores at the moment of decision
# add_wave -radix dec $T/dut/u_co/smem

# 4) run to the end (~3-4 min), then fit the view
run all
catch {wave_zoom_fit}
puts "=== done: look for 'NSPUF INIT PASS' above ==="
