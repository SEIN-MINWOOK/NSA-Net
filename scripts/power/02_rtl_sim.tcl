run all
open_saif nspuf_auth_rtl.saif
log_saif [get_objects -r /saif_rtl_tb/dut/*]
run all
close_saif
quit
