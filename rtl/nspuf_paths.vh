// nspuf_paths.vh - location of the data/ folder (hex memory-initialisation files)
//   project/create_project.tcl rewrites this file with the absolute path of the unpacked package.
//   Without the script, set NSPUF_DATA_DIR to <package>/data/ by hand (absolute path, '/' separators,
//   trailing '/'). Synthesis ($readmemh for the bitstream-embedded parameters) and every testbench use it.
`ifndef NSPUF_DATA_DIR
`define NSPUF_DATA_DIR "./data/"
`endif
