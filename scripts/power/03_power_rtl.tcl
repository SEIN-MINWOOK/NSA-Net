# run in the folder that holds nspuf_auth_rtl.saif (written by 02_rtl_sim.tcl)
open_checkpoint ../../vivado/nspuf_board.runs/impl_1/nspuf_board_top_routed.dcp
read_saif -strip_path saif_rtl_tb/dut -file nspuf_auth_rtl.saif
report_power -file power_saif_rtl.rpt
report_power -hierarchical_depth 2 -file power_saif_rtl_hier.rpt
