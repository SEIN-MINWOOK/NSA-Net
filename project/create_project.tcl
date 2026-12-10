# create_project.tcl - Vivado 2018.3 project for the NSA-Net FPGA authenticator
# Usage (Vivado Tcl console or batch):  source <package>/project/create_project.tcl
#   - creates <package>/vivado/nspuf_board.xpr  (part xc7a75tfgg484-1, top nspuf_board_top)
#   - writes rtl/nspuf_paths.vh with the absolute path of <package>/data/
#   - synthesis/implementation strategies: Vivado defaults
set root [file normalize [file join [file dirname [info script]] ..]]

# 1) data location for $readmemh (bitstream-embedded parameters and testbenches)
set fh [open $root/rtl/nspuf_paths.vh w]
puts $fh "// nspuf_paths.vh - written by project/create_project.tcl"
puts $fh "`ifndef NSPUF_DATA_DIR"
puts $fh "`define NSPUF_DATA_DIR \"$root/data/\""
puts $fh "`endif"
close $fh

# 2) project
create_project nspuf_board $root/vivado -part xc7a75tfgg484-1 -force

# 3) design sources
set rtl [list sdp_ram.v seqdiv.v rsqrt.v layernorm_mp.v l2norm_mp.v cosauth_mp.v nspuf_engine.v board_io.v nspuf_board_top.v]
foreach f $rtl { add_files -norecurse -fileset sources_1 $root/rtl/$f }
add_files -norecurse -fileset sources_1 $root/rtl/nspuf_paths.vh
set_property file_type {Verilog Header} [get_files $root/rtl/nspuf_paths.vh]
set_property include_dirs [list $root/rtl] [get_filesets sources_1]
set_property top nspuf_board_top [get_filesets sources_1]

# 4) constraints
add_files -norecurse -fileset constrs_1 $root/project/nspuf_board.xdc
set_property target_constrs_file $root/project/nspuf_board.xdc [get_filesets constrs_1]

# 5) simulation sources (top = nspuf_init_tb: accept / reject cases)
foreach f [list nspuf_init_tb.v nspuf_engine_tb.v nspuf_novel_tb.v] { add_files -norecurse -fileset sim_1 $root/tb/$f }
set_property include_dirs [list $root/rtl] [get_filesets sim_1]
set_property top nspuf_init_tb [get_filesets sim_1]
set_property top_lib xil_defaultlib [get_filesets sim_1]
update_compile_order -fileset sources_1
update_compile_order -fileset sim_1

puts "=== project created: $root/vivado/nspuf_board.xpr ==="
puts "Simulation: Run Behavioral Simulation -> 'run all'   (sim top: nspuf_init_tb / nspuf_engine_tb / nspuf_novel_tb)"
puts "Board     : Run Synthesis -> Run Implementation -> Generate Bitstream"
