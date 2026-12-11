// Copyright lowRISC contributors (OpenTitan project).
// Licensed under the Apache License, Version 2.0, see LICENSE for details.
// SPDX-License-Identifier: Apache-2.0
//
// Controller Core state machine for Command/Response processing and handling of bus events
// including In-Band Interrupts.

module i3c_controller_fsm
  import i3c_controller_pkg::*;
  import i3c_fifo_pkg::*;
  import i3c_hci_pkg::*;
  import i3c_pkg::*;
  import i3c_reg_pkg::*;
#(
  parameter int unsigned ClkFreq       = 50_000_000,
  parameter int unsigned DataWidth     = 32,
  // Number of bits required to express the maximum depth of any FIFO.
  parameter int unsigned FIFODepthW    = i3c_fifo_pkg::DepthW,
  // Number of entries in each of the DAT and the DCT.
  parameter int unsigned NumDATEntries = i3c_pkg::NumDATEntries,
  parameter int unsigned NumDCTEntries = i3c_pkg::NumDCTEntries,
  // Width of DCT entry, in bytes.
  parameter int unsigned DCTMaskW      = $bits(i3c_dct_mem_t) / 8,

  // Derived parameters.
  localparam int unsigned DATAddrW = $clog2(NumDATEntries),
  localparam int unsigned DCTAddrW = $clog2(NumDCTEntries)
) (
  // Clock and reset for system interface.
  input                       clk_i,
  input                       rst_ni,

  // Control inputs.
  input                       enable_i,
  input                       enable_stby_i,
  input                       sw_reset_i,
  input                       fifo_rst_i[FIFO_Count],
  input  i3c_ctrl_gstate_e    gstate_i,

  // Status outputs.
  output                      inactive_o,
  output                      suspending_o,
  output                      aborted_o,           // Abort request handled.
  output                      transfer_failed_o,   // Transfer encountered an error.
  output                      transfer_aborted_o,  // One or more transfers aborted.

  // Heart beat signal.
  output                      heart_beat_o,

  // Configuration.
  input  i3c_reg2hw_t         reg2hw_i,
  input  hc_control_t         hc_control_i,  // Implemented as `hwext`.

  // Software writes to the current DCT index.
  input                       dct_idx_qe_i,
  input        [DCTAddrW-1:0] dct_idx_q_i,

  // Blocked device addresses.
  input                 [6:0] addr_blocked_i[NumBlocked],
  input                 [6:0] mask_blocked_i[NumBlocked],

  // Interrupt signals.
  output i3c_hc_intr_t        intr_hc_o,

  // Software writes to the DAT must update the DAT cache.
  input                 [1:0] sw_datc_we_i,
  input        [DATAddrW-1:0] sw_datc_widx_i,
  input  i3c_datc_wdata_t     sw_datc_wdata_i,

  // Reads from Device Address Table (DAT).
  output                      dat_re_o,
  output       [DATAddrW-1:0] dat_idx_o,
  input  i3c_dat_mem_t        dat_rdata_i,

  // Writes to Device Characteristics Table (DCT).
  output                      dct_we_o,
  output       [DCTAddrW-1:0] dct_idx_o,
  output       [DCTMaskW-1:0] dct_wmask_o,
  output i3c_dct_mem_t        dct_wdata_o,

  // Reads from Command Queue.
  output                      cmd_desc_rready_o,
  input                       cmd_desc_rvalid_i,
  input       [DataWidth-1:0] cmd_desc_rdata_i,

  // Writes to Response Queue.
  output                      rsp_desc_wvalid_o,
  output      [DataWidth-1:0] rsp_desc_wdata_o,
  input                       rsp_desc_wready_i,
  input                       rsp_desc_wfull_i,

  // Reads from Tx Data Buffer.
  output                      txbuf_rready_o,
  input                       txbuf_rvalid_i,
  input       [DataWidth-1:0] txbuf_rdata_i,
  input                       txbuf_rempty_i,
  input        [FIFODepthW:0] txbuf_rused_i,

  // Writes to Rx Data buffer.
  output                      rxbuf_wvalid_o,
  output      [DataWidth-1:0] rxbuf_wdata_o,
  input                       rxbuf_wready_i,
  input                       rxbuf_wfull_i,
  input        [FIFODepthW:0] rxbuf_wavail_i,

  // Writes to In Band Interrupt Queue.
  output                      ibi_data_wvalid_o,
  output      [DataWidth-1:0] ibi_data_wdata_o,
  input                       ibi_data_wready_i,
  input                       ibi_data_wfull_i,

  // Writes to IBI Status Descriptor FIFO.
  output                      ibi_stat_wvalid_o,
  output      [DataWidth-1:0] ibi_stat_wdata_o,
  input                       ibi_stat_wready_i,
  input                       ibi_stat_wfull_i,

  // Broadcast CCCs received in Standby Controller mode.
  input                       stby_bcst_wvalid_i,
  input       [DataWidth-1:0] stby_bcst_wdata_i,
  output                      stby_bcst_wready_o,

  // Start request signaling from Targets.
  input                       trx_sreq_i,

  // Timing parameters; target- and transfer-invariant.
  output         [TmCycW-1:0] tcas_d2_o,
  output         [TmCycW-1:0] tcbp_d2_o,

  // Polling of Targets; Passive Hot-Join and unexpected disconnections.
  input                       poll_now_i,

  // Retrying of NACked commands.
  output                      cmd_nacked_o,
  input                       cmd_retry_i,

  // Request to the transceiver.
  output                      trx_dvalid_o,
  input                       trx_dready_i,
  output i3c_ctrl_trx_req_t   trx_dreq_o,

  // Arbitration outcomes from the transceiver.
  input                       trx_avalid_i,
  input  i3c_ctrl_trx_arb_t   trx_arb_i,
  output                      trx_aready_o,

  // Read data from the transceiver.
  input                       trx_rdvalid_i,
  input  i3c_ctrl_trx_rdata_t trx_rdata_i,

  // Response from the transceiver.
  input                       trx_rvalid_i,
  output                      trx_rready_o,
  input  i3c_ctrl_trx_rsp_t   trx_rsp_i,

  // CE[3:0] error conditions (Table 44).
  output                [3:0] ctrl_error_o,

  // Debug Extended Capability.
  output logic          [5:0] bcl_tfr_ststat_o,
  output                [3:0] cmd_tid_o
);

  import i3c_consts_pkg::*;

  localparam int unsigned Log2DW = $clog2(DataWidth);

  // The type of transfer being performed.
  // - not all transfers are the result of Command Descriptors; Targets may also initiate transfers.
  // - note also that `cmd_state` is valid only for Command transfers, and that we may have to
  //   handle a non-Command transfer whilst a Command is awaiting a retry.
  // - the transfer type may change in response to losing address arbitration.
  i3c_ctrl_trans_type_e trans_type;

  // We collect the lower half of the Command Descriptor from the FIFO but leave the upper half
  // in place until the command is completed.
  logic                 cmdq_lo_valid;  // Validity indicator; has been retrieved from the FIFO.
  logic [DataWidth-1:0] cmdq_lo_data;   // Lower half (1 DWORD).

   // Current Command from Driver via the Command Queue.
  logic [$bits(i3c_xfer_cmd_imm_t)-1:0] cmd_raw;      // 2 DWORDs.
  assign cmd_raw = {cmd_desc_rdata_i, cmdq_lo_data};  // Current and previous DWORDs.

  // Current HCI Command State; the Command Descriptor must be from the HCI Command Queue, since
  // there is no support for DMA currently.
  i3c_ctrl_cmd_hci_t   cmd_hci;

  // Current Command State, no matter the source of the Command Descriptor.
  i3c_ctrl_cmd_state_t cmd_state;
  logic phase_complete;  // A CCC command may consist of multiple phases.
  logic cmd_complete;    // Indicates completion of a transfer driven by any Command Descriptor.

  // Result of command decoding.
  // - we are required to detect any illegal/invalid combination of values in Command Descriptors.
  // - this is valid from `CmdDecode` onwards because it depends upon the Device Address Table entry
  //   as well as the Command Descriptor.
  logic cmd_dec_err;
  // Is the Target address for this command phase blocked?
  logic cmd_addr_blocked;
  // Was the command `Nack`ed too many times?
  logic cmd_nack_excess;

  // Enable Broadcast Address, in the 'Operating Context' of queued Transfer Commands (HCI 8.4.2.2).
  // - the specification does not seems to state how this should interact with `IBA_INCLUDE.` The
  //   point of this feature is to reduce the response latency to IBIs, so we play safe and use OR.
  logic pio_bcst_addr_en;
  wire use_bcst_addr = pio_bcst_addr_en | hc_control_i.iba_include.d;  // hwext, so use `d`.

  // Source of the current command.
  i3c_ctrl_cmd_src_e cmd_source;

  // Command state, for the _current_ Command Descriptor; not necessarily from the Command Queue.
  wire use_cmd_auto = (cmd_source != CmdSrc_HCI);
  // Are the Target properties such as the Dynamic Address to be gleaned from the DAT entry?
  // - Polling and DISEC cannot rely upon a DAT entry; they supply the Target properties directly.
  wire use_dat      = !(cmd_source inside {CmdSrc_DISEC, CmdSrc_Poll});

  // State information pertaining to commands that are pending.
  // Note: since DISEC and Auto-Command are never simultaneously required we could reduce the state
  //       size.
  logic                autocmd_pending;
  logic                autocmd_separate;
  logic [DATAddrW-1:0] autocmd_dat_idx;
  logic                disec_pending;
  logic          [6:0] disec_addr;
  logic          [1:0] disec_evt;  // 0 = INT, 1 = CR, 2 invalid, 3 = HJ (Table 19).

  // Dynamic address to be used for non-HCI commands.
  // - for polling, we address the highest unconditionally available I3C address (7'h77) but it
  //   doesn't matter whether we get a response; really we just need a valid address.
  // - the MSB is a parity bit but DISEC and Auto-Command handling does not use it; it's required
  //   only for the ENTDAA read phase (see `i3c_ctrl_req_gen`).
  wire [7:0] dynaddr_auto = (cmd_source == CmdSrc_DISEC) ? {1'b0, disec_addr} : 8'h77;

  // These Auto-Command properties may just be derived from the DAT entry; no extra store required.
  i3c_xfer_mode_e autocmd_mode;
  logic [7:0] autocmd_code;

  // Auto-Command descriptor.
  // - response to an IBI that matches against the Target's Auto-Command properties.
  // - automatic issue of DISEC after rejecting an IBI request.
  // - polling during periods of inactivity, to check for Passive Hot-Join Targets.
  i3c_xfer_cmd_desc_t cmd_auto;
  always_comb begin
    cmd_auto = '0;  // Most of the fields are zero.
    unique case (cmd_source)
      // Auto-Command feature; retrieves Private Read data after a qualifying In-Band Interrupt.
      // - issue a Sr after the IBI Payload fetch, and then - switching into HDR-DDR mode if
      //   required - perform the Private Read immediately. This will be a single read phase,
      //   terminated by the Target.
      CmdSrc_AutoCmd: begin
        // Use a Regular Transfer for Auto-Command read operations.
        // - never a CCC transfer, but `cp` depends on the bus mode.
        cmd_auto.cmd_reg.cmd_attr  = CmdAttr_RegTransfer;
        cmd_auto.cmd_reg.cmd       = i3c_ccc_e'(autocmd_code);
        cmd_auto.cmd_reg.cp        = (autocmd_mode == XferMode_HDRDDR);
        cmd_auto.cmd_reg.dev_index = 5'(autocmd_dat_idx);
        cmd_auto.cmd_reg.mode      = autocmd_mode;
        cmd_auto.cmd_reg.rnw       = 1'b1;
        cmd_auto.cmd_reg.toc       = 1'b1;
        // Set the data length to the maximum value so that we keep issuing SDR read requests
        // and we do not artificially limit the maximum length of the IBI payload; HDR-DDR supports
        // only even length transfers.
        cmd_auto.cmd_reg.data_length = {15'h7fff, autocmd_mode != XferMode_HDRDDR};
      end

      // Disable In-Band Interrupt or Hot-Join Request after one is NACKed, to prevent recurrence.
      CmdSrc_DISEC: begin
        // DISEC is most simply sent as an Immediate Transfer command because this can carry the
        // write data within the command descriptor.
        cmd_auto.cmd_imm.cmd_attr    = CmdAttr_ImmTransfer;
        cmd_auto.cmd_imm.cmd         = disec_evt[1] ? DISECB : DISEC;  // HJ must be broadcast.
        cmd_auto.cmd_imm.cp          = 1'b1;
        // dev_index will not be used, because the interrupting Target may be unknown to us.
        cmd_auto.cmd_imm.dtt         = 3'd1;
        cmd_auto.cmd_imm.mode        = XferMode_SDR0;
        // RnW remains as zero (write), WROC likewise (no response).
        cmd_auto.cmd_imm.toc         = 1'b1;
        cmd_auto.cmd_imm.data_byte_1 = 8'h01 << disec_evt;
      end

      // Polling when the bus is inactive, to detect any Passive Hot-Join Targets.
      // - we must swallow the read data and response in the event of receiving an ACK.
      CmdSrc_Poll: begin
        cmd_auto.cmd_reg.cmd_attr    = CmdAttr_RegTransfer;
        cmd_auto.cmd_reg.cmd         = GETSTATUS;
        cmd_auto.cmd_reg.cp          = 1'b1;
        // dev_index and dtt remain as zero; not required.
        cmd_auto.cmd_reg.mode        = XferMode_SDR0;
        cmd_auto.cmd_reg.rnw         = 1'b1;
        // WROC remains as zero (no response).
        cmd_auto.cmd_reg.toc         = 1'b1;
        cmd_auto.cmd_reg.data_length = 16'h2;
      end

      // `cmd_auto` not being used; respond to HCI Command Descriptors and Start Requests.
      default: begin end
    endcase
  end

  // Interpretations of the raw Command Descriptor DWORDs.
  i3c_xfer_cmd_intern_ctrl_t cmd_intn;
  i3c_xfer_cmd_addr_assgn_t cmd_daa;
  i3c_xfer_cmd_combo_t cmd_combo;
  i3c_xfer_cmd_reg_t cmd_reg;
  i3c_xfer_cmd_imm_t cmd_imm;

   // Initial dispatch/reject check on commands.
  logic cmd_init_ok;

  // Command Descriptor fields/properties.
  // - derived combinationally from the current Command Descriptor; no additional storage.
  i3c_ctrl_cmd_attrs_t cmd_attrs;
  // Some helpers indicating the type of Command Descriptor; just for brevity.
  wire cmd_is_intn_ctrl  = (cmd_attrs.attr == CmdAttr_InternalCtrl);
  // Using the CCC details, rather than the `attr` field, allows the Host driver to construct ENTDAA
  // commands directly from Regular Transfer descriptors.
  wire cmd_is_entdaa     = (cmd_attrs.is_ccc && cmd_attrs.ccc == ENTDAA);
  // A NACK of the I3C Broadcast Address is Error Type CE2, except in the ENTDAA read phase.
  wire nack_is_ce2       = cmd_attrs.addr_bcst & !(cmd_is_entdaa & cmd_attrs.rnw);

  // Device Address Table entry.
  // - a single command descriptor may involve the reading and use of multiple DAT entries.
  i3c_dat_mem_t dat_entry;

  // Command validation and decoding.
  // - commands come from the Command Queue and - at some point - Auto-Command handling.
  // - Scheduled Commands are presently not implemented at all.
  i3c_cmd_decode #(
    .NumBlocked   (NumBlocked),    // Number of blocked address settings supported.
    .NumDATEntries(NumDATEntries)  // Number of entries within the DAT.
  ) u_cmd_decode (
    // Current command state.
    // - for phase-dependent command properties.
    .cmd_state_i    (cmd_state),

    // Use the DAT entry to discover Target properties?
    .use_dat_i      (use_dat),
    // Device Address Table entry; the transfer mode depends upon this.
    .dat_entry_i    (dat_entry),

    // Dynamic Address to be used for DISEC and Polling operations.
    .dynaddr_auto_i (dynaddr_auto),

    // Auto-Command handling/DISEC/Polling, rather than HCI Command Queue?
    .use_auto_i     (use_cmd_auto),
    // Raw command descriptor DWORDs from the Command Queue.
    .cmd_queue_i    (cmd_raw),
    // Auto command descriptor.
    .cmd_auto_i     (cmd_auto),

    // Configuration.
    .use_bcst_addr_i(use_bcst_addr),
    .addr_blocked_i (addr_blocked_i),
    .mask_blocked_i (mask_blocked_i),

    // Initial validity check of a Command Descriptor.
    .init_ok_o      (cmd_init_ok),

    // Command attributes, derived combinationally from the current Command Descriptor.
    .cmd_attrs_o    (cmd_attrs),

    // Interpretations of the input Command Descriptor.
    .cmd_intn_o     (cmd_intn),
    .cmd_daa_o      (cmd_daa),
    .cmd_combo_o    (cmd_combo),
    .cmd_reg_o      (cmd_reg),
    .cmd_imm_o      (cmd_imm),

    // Response status; ErrStatus_SUCCESS iff the command is accepted by the decoder.
    .err_o          (cmd_dec_err),
    // Have accesses to the Target address of this command been blocked?
    .blocked_o      (cmd_addr_blocked)
  );

  // Current and next states.
  i3c_ctrl_fsm_state_e state_q, state_d;

  // Transmit data comes from an Immediate Data Transfer command?
  wire txd_imm = &{cmd_attrs.attr == CmdAttr_ImmTransfer, |cmd_imm.dtt, cmd_imm.dtt != 3'h5};
  // Transmit data comes from an Address Assignment command?
  // - both SETDASA and ENTDAA need to transmit the Dynamic Address to the Target.
  wire txd_daa = (cmd_attrs.attr == CmdAttr_AddrAssignment);

  // The final word of any transfer may require special treatment.
  logic data_last;
  // Any more data?
  logic data_left;
  // Data transfer state.
  logic [15:0] next_len;
  logic [15:0] data_len;
  assign data_left = |data_len;
  assign data_last = (data_len <= 'h4);
  assign next_len  = data_last ? 16'b0 : (data_len - 'h4);
  // Data length for the next transfer.
  wire [1:0] dlen = (|(data_len >> 2) ? 2'b11 : (data_len[1:0] - 2'b01));  // Byte(s).

  // Start thresholds are specified as being 'at least 2^(N+1)' so a right shift here is cheapest.
  // - we can never be starting both Rx and Tx simultaneously, so we employ MUXing here.
  wire [FIFODepthW:0] buf_words = cmd_attrs.rnw ? rxbuf_wavail_i : txbuf_rused_i;
  wire [2:0] start_thld = cmd_attrs.rnw ? reg2hw_i.data_buffer_thld_ctrl.rx_start_thld.q
                                        : reg2hw_i.data_buffer_thld_ctrl.tx_start_thld.q;
  // Some commands do not require the Tx Buffer.
  wire cmd_no_txd = |{cmd_attrs.attr == CmdAttr_ImmTransfer,
                      cmd_attrs.attr == CmdAttr_RegTransfer && ~|cmd_attrs.data_len};
  wire buf_words_enough = (16'({buf_words, 2'b00}) >= cmd_attrs.data_len);
  // The start threshold or the data length must be satisfied before the command may be dispatched.
  wire cmd_start  = |{cmd_no_txd, buf_words[FIFODepthW:1] >> start_thld, buf_words_enough};

  // Tx Data for passing to the CCC handling and/or sending to the transceiver.
  logic [DataWidth-1:0] tx_data;
  // Rx Data for passing to the CCC handling and/or writing into the buffer.
  logic [DataWidth-1:0] rx_data;

  // Number of bytes in the current transceiver response.
  localparam int unsigned Log2DBW = Log2DW - 3;
  wire [Log2DBW:0] rx_len = trx_rdata_i.rlen;
  // Track the number of bytes of received data.
  // - this is used for CCC handling, Private Reads _and_ IBI payload reception.
  logic [15:0] rx_data_len;
  wire  [15:0] rx_next_len = rx_data_len + 16'(rx_len);

  // ------------------------------- Arbitration Requests from Targets -----------------------------

  // Start request received from Target?
  logic start_request;
  // Requests from I3C targets.
  // - these are valid only when arbitration has been lost and the FSM is in one of the following
  //   states: WaitArb, WaitAckb, SendAckb, HotJoin, CRR, IBICheck.
  // - although `trx_avalid_i` is asserted only in `WaitArb`, the request data is held stable by
  //   the transceiver logic.
  wire hotjoin_req = !trx_arb_i.ibi & (trx_arb_i.addr == 7'h02);  // Hot-Join address is 7'h02.
  wire cr_role_req = !trx_arb_i.ibi & (trx_arb_i.addr != 7'h02);  // Anything else is a CRR.
  wire ibi_req     =  trx_arb_i.ibi;

  // Whether to reject the Target's request, having looked up its dynamic address in the DAT.
  logic ibi_reject, crr_reject, ibi_payload;
  i3c_xfer_mode_e xfer_mode;
  logic arb_nack;

  // Did the most recent Command Transfer, IBI request, Hot-Join or CRR receive a NACK in response?
  logic nacked;
  // Transfer mode for IBI payload fetch.
  i3c_xfer_mode_e ibi_xfer_mode;

  // Access to the Device Address Table (DAT) cache.
  logic                datc_req;
  logic                datc_gnt;
  logic                datc_hit;
  logic [DATAddrW-1:0] datc_idx;

  // Auto-Command behavior (HCI 6.11).
  wire [7:0] mdb = rx_data[7:0];
  logic ibirx_is_mdb;
  wire autocmd_fetch = &{trx_rdvalid_i, ibirx_is_mdb,
                        (mdb & dat_entry.autocmd_mask) == dat_entry.autocmd_value};

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      // Auto-Command state information.
      autocmd_pending  <= 1'b0;
      autocmd_separate <= 1'b0;
      autocmd_dat_idx  <= 'b0;
      // DISEC state information.
      disec_pending    <= 1'b0;
      disec_addr       <= 7'b0;
      disec_evt        <= 'b0;
      ibirx_is_mdb     <= 1'b0;
    end else if (sw_reset_i) begin
      autocmd_pending <= 1'b0;
      disec_pending   <= 1'b0;
      ibirx_is_mdb    <= 1'b0;
    end else if (enable_i) begin
      if (datc_req & datc_gnt) begin
        // Issue DISEC for an IBI or HJ request that is denied:
        // - an IBI DISEC is a Direct SET CCC, but a Hot-Join DISEC must be a Broadcast CCC.
        disec_pending <= arb_nack;
        disec_addr    <= trx_arb_i.addr;
        disec_evt     <= {hotjoin_req,                 // 2 invalid, 3 = HJ (Table 19).
                          hotjoin_req | cr_role_req};  // 0 = INT, 1 = CR.
      end else if (cmd_source == CmdSrc_DISEC) begin
        // As soon as we've started an attempt, ensure that the `pending` indicator is cleared.
        // - this follows a repeated start, so we cannot lose arbitration.
        disec_pending <= 1'b0;
      end
      // Capture the DAT index that produced the hit; we shall need this to read the full DAT entry.
      if (&{datc_req, datc_gnt, datc_hit}) autocmd_dat_idx <= datc_idx;

      // When receiving the MDB (first byte of any IBI payload), we must decide whether to issue
      // an Auto-Command Read command afterwards.
      if (datc_req | trx_rdvalid_i) ibirx_is_mdb <= datc_req;
      // Capture Auto-Command decision and coalesced/separated report configuration.
      // - since IBI/Auto-Command handling is automatic and at this stage invisible to software,
      //   there's a risk of software changing the `AUTOCMD_DATA_RPT` field mid-transfer; store it.
      if (autocmd_fetch) begin
        autocmd_pending  <= 1'b1;
        autocmd_separate <= hc_control_i.autocmd_data_rpt.d;  // hwext, so use `d`.
      end else if (cmd_source == CmdSrc_AutoCmd) begin
        // As soon as we've started an attempt, ensure that the `pending` indicator is cleared.
        // - this follows a repeated start, so we cannot lose arbitration.
        autocmd_pending <= 1'b0;
      end
    end
  end

  // Transfer mode to be used for Auto-Command reads.
  //
  // Note: `autocmd_mode` and `autocmd_mode` are just fields within the DAT entry, so we just ensure
  //       that we have the DAT entry available at the same time as the MDB. We may then decide
  //       whether to set `autocmd_pending`.
  assign autocmd_mode = i3c_xfer_mode_e'(dat_entry.autocmd_mode);
  // AUTOCMD_HDR_CODE is sanitized as per HCI 6.11.2 to ensure that it is a Read transfer.
  assign autocmd_code = dat_entry.autocmd_hdr_code[58] ? dat_entry.autocmd_hdr_code : 8'h80;

  // Command Queue enabled?
  // - software may choose to Run/Stop PIO Command Queue handling at any point.
  // - do not start command processing either when Disabled or when Abort requested.
  // - note that there are two Abort mechanisms (Host Controller via `HC_CONTROL`, and PIO-local
  //   via `PIO_CONTROL`).
  wire cmd_enabled = reg2hw_i.pio_control.enable.q & reg2hw_i.pio_control.rs.q &
                    !reg2hw_i.pio_control.abort.q & !hc_control_i.abort.d;

  // Requests from the HCI Driver software; Command Descriptors are formed of two DWORDs.
  // Note: although we may know that there _are_ at least two DWORDs, there may be a delay in
  // reading the second.
  wire cmd_avail = &{cmd_enabled, cmdq_lo_valid, cmd_desc_rvalid_i};
  // Can we dispatch a command yet?
  // - do not commit to starting a command until we know that we can post a response when required.
  // - helps reduce the latency in responding to Target requests such as IBIs.
  wire cmd_dispatch = &{cmd_avail, cmd_start, !(cmd_attrs.wroc & rsp_desc_wfull_i),
                        // Retrying occurs only after the programmed delay has elapsed.
                        !cmd_hci.available | cmd_retry_i,
                        // We must also be permitted to proceed with Command processing.
                        gstate_i == GState_Running};
  // Some command descriptors must be rejected immediately.
  wire cmd_reject   = &{cmd_avail, !cmd_init_ok, !rsp_desc_wfull_i};
  // If we're aborting, then any command descriptor shall be aborted if it was not rejected above;
  // commands rejected during 'stage one' decoding receive `NOT_SUPPORTED` responses.
  // Aborting of Command Descriptor sequences stops with command rejection, `TOC` on a valid command
  // descriptor, or descriptor exhaustion.
  wire cmd_abort    = &{cmd_avail, cmd_hci.aborting, !rsp_desc_wfull_i};
  // Controller Abort?
  // - transition into Aborted as soon as possible without generating I3C bus errors.
  wire ctrl_abt_now = (gstate_i == GState_Aborting);
  wire ctrl_abt_clr = (gstate_i != GState_Aborted);
  // Controller Abort or PIO Abort?
  wire abort_now    = ctrl_abt_now | reg2hw_i.pio_control.abort.q;
  // Disable the Controller?
  wire disable_now  = (gstate_i == GState_Disabling);

  // Bus state retains information about the current mode; the Controller must switch mode and
  // speed if required when starting a new command.
  i3c_ctrl_bus_state_t bus_state;
  wire curr_ddr = (bus_state.mode == XferMode_HDRDDR) & !bus_state.i2c;

  // Start request received from one or more Targets; this can only happen in SDR mode.
  assign start_request = trx_sreq_i & !curr_ddr;

  // Poll Targets, for Passive Hot-Join Targets?
  wire poll_targets = reg2hw_i.bus_control.passive_poll_en.q & poll_now_i;

  // Direct drive request from software.
  wire direct_drive = reg2hw_i.phy_config.ctrl_direct_drive_en.q;

  // Dispatch of a subsequent command shall not happen until there is a verdict on its predecessor,
  // in case it fails.
  typedef struct packed {
    logic       pending;
    // --- the following fields are valid only if `pending` is set. ---
    logic       dec_err;   // Error returned from command decoding?
    logic       dec_abt;   // Abort handling?
    logic       nack_det;  // Too many NACK responses to command?
    logic       icc;       // Internal Control command; no transfer response to await.
    logic       wroc;      // Write Response on Completion.
    logic       rnw;       // Read not Write.
    logic [3:0] tid;       // Transaction ID from the Command Descriptor.
  } rsp_info_t;
  rsp_info_t rsp_info;

  // Just posted in this clock cycle; allow Command processing to proceed a cycle earlier.
  logic rsp_posted;
  // Post a response in this cycle?
  logic rsp_post;
  // The response status to be posted; ErrStatus_SUCCESS indicates succesful completion.
  i3c_err_status_e rsp_status;

  // First transmission of I3C Broadcast Address Header?
  //
  // - The open drain timing is more relaxed for the first I3C Broadcast address, so that I3C
  //   devices can see it even if they have spike filters enabled.
  logic i3c_first;

  logic hj_crr_captured;
  logic ibi_capt_crr_hj;

  // Next state for `CmdDecode` when successful, because it's a bit more involved.
  i3c_ctrl_fsm_state_e dec_state_d;
  always_comb begin
    // Here we need only handle the Command Descriptors that `i3c_cmd_decode` did not reject.
    unique case (cmd_attrs.attr)
      CmdAttr_InternalCtrl: begin
        // When a Critical Section is in effect (HCI 6.15.1.2), anything Internal Control Command
        // that is not 'Leave Critical Section' must be rejected.
        unique case (cmd_intn.mipi_cmd)
          // These commands just modify the Controller internal state; no bus activity.
          MIPICmd_NoOp,
          MIPICmd_BroadAddrEnable,
          MIPICmd_EndXferHDR: dec_state_d = cmd_hci.rst_csect ? CmdDecErr : Idle;
          // The Target Reset Pattern command may involve RSTACT CCC handling.
          MIPICmd_TargRstPattern:
            unique case (i3c_reset_op_type_e'(cmd_intn.mipi_reserved[13:12]))
              // Entering can be handled instantaneously, unless already entered.
              RstOpType_RSTACT: dec_state_d = cmd_hci.rst_csect ? CmdDecErr : Idle;
              RstOpType_Single: dec_state_d = cmd_hci.rst_csect ? CmdDecErr : TargRst;
              RstOpType_Leave:  dec_state_d = TargRst;
              default: dec_state_d = CmdDecErr;
            endcase
          // TODO(#31304): The following is not yet implemented.
          MIPICmd_CtrlSDARecovery: dec_state_d = CmdDecErr;
          // TODO(#31308): Standby Controller Role presently not supported.
          MIPICmd_CtrlHandoff,
          MIPICmd_AttemptDBR: dec_state_d = CmdDecErr;
          default: dec_state_d = CmdDecErr;
        endcase
      end
      // Normal command decoding.
      default: dec_state_d = (cmd_attrs.ddr & curr_ddr) ? CmdWord :
                                              curr_ddr  ? ExitHDR :
                                    cmd_state.rep_start ? CmdAddr : StartSDR;
    endcase
  end

  // Next state at the end of a command phase.
  // TODO: We may want to handle aborting here too?
  i3c_ctrl_fsm_state_e phsend_state_d;
  assign phsend_state_d = (cmd_attrs.toc & ~|cmd_state.reps_left) ? (cmd_attrs.ddr ? ExitHDR
                                                                                   : StopSDR)
                                                                  : (cmd_attrs.ddr ? ReStHDR
                                                                                   : RepStSDR);
  // Next state for data transfer;
  // - zero length transfers must be supported (Write only), for Direct SET CCCs, so we sometimes
  //   need to bypass the `TxData` state.
  i3c_ctrl_fsm_state_e xfer_state_d;
  assign xfer_state_d = cmd_attrs.rnw ? RxData :
                            |data_len ? TxData :
                        cmd_attrs.ddr ? TxCRC  : phsend_state_d;

  // Transition to the next state?
  // - most of these states are waiting on the occurrence of an external event that occurs on a
  //   slower timescale than the state transitions of the FSM which operates on the main IP clock.
  // - the `proceed` signal therefore indicates whether the FSM shall advance, typically driven by:
  //   - command/response queue.
  //   - transceiver activity.
  logic proceed;
  always_comb begin
    proceed = 1'b0;
    unique case (state_q)
      // TODO(#31304): We should perhaps wait here for Bus Available or even Bus Idle condition,
      // rather than assume it is safe for us to start up and take control of the I3C bus?
      Inactive:  proceed = 1'b1;  // Transition to Idle only occurs when enabled.
      Disabling: proceed = rsp_posted | !rsp_info.pending;
      // We leave the Idle state because command(s) are pending, or because the transceiver has
      // notified us of the Start request of one or more Target(s).
      Idle:      proceed = |{direct_drive, disable_now, cmd_abort, cmd_reject, cmd_dispatch,
                             start_request, poll_targets};
      // TODO(#31304): Transition to disabled state is not completely clean at present; we must
      // ensure that the transceiver has become inactive, and then issue HDR Exit/Stop signaling
      // as appropriate; the intention is to sit in the 'Continue' state when awaiting another
      // Command Descriptor after Sr/HDR Restart, or transceiver response and posting after
      // a P/HDR Exit. Possibly, two separate states would be more sensible?
      Continue:  proceed = |{cmd_abort, cmd_reject, cmd_dispatch};

      CmdBegin:  proceed = 1'b1;  // DAT always available for reads.

      // We can proceed only as far as the DATCapt state before we're committed to the newly-
      // collected command, which means its predecessor must have completed.
      DATCapt:   proceed = rsp_posted | !rsp_info.pending;

      // Sending a request to the transceiver logic.
      StartSDR,
      StopSDR,
      RepStSDR,
      CmdArb,
      RepStPriv,
      CCCFrame,
      CmdAddr,
      SendAckb,
      EnterDDR,
      ExitHDR,
      ReStHDR,
      CmdWord,
      TxData,
      RxData,
      RxDChar,
      TxDAddr,
      TxCRC,
      RxCRC:     proceed = trx_dready_i;  // Transceiver has accepted the request.
      RxWait:    proceed = trx_rdvalid_i | trx_rvalid_i;  // Await data or transfer result.

      WaitArb,
      WaitAckb,
      WaitDAckb: proceed = trx_avalid_i;  // Arbitration information available.

      // Controller Role Requests. TODO(#31308): No support for CRR presently.
      // - a rejected request produces no IBI Status Descriptor unless software asked to be
      //   notified (`IBI_NOTIFY_CTRL`), so there is then nothing to wait for.
      CRR:       proceed = hj_crr_captured | !ibi_capt_crr_hj;
      // Hot-Join Requests.
      HotJoin:   proceed = hj_crr_captured | !ibi_capt_crr_hj;

      // In-Band Interrupt reception.
      IBICheck:  proceed = 1'b1;
      IBIRxData: proceed = trx_dready_i;  // Request accepted.
      IBIRxWait: proceed = trx_rdvalid_i | trx_rvalid_i;  // Await data or transfer result.

      // Command failures; these are non-fatal errors which are posted as responses.
      CmdDecErr,                  // Command was rejected as invalid.
      CmdDecAbt: proceed = 1'b1;  // Aborting the remaining commands of a sequence.

      // TODO(#31304): Implement this as more than a single issue; in more general use it shall be
      // issued following a RSTACT CCC Command Descriptor with TOC set.
      // - this is just for initial testing; there are various RSTACT CCC operations here.
      TargRst,
      TargRstSr,
      TargRstP:  proceed = trx_dready_i;

      // Under software direct-driving of the pins we must wait until this mode is disabled.
      DirectDrv: proceed = trx_dready_i;

      // Controller Abort request; driver involvement is required to exit this state.
      Aborting:  proceed = rsp_posted | !rsp_info.pending;
      Aborted:   proceed = |{direct_drive, disable_now, ctrl_abt_clr};

      // Transient states are covered here...
      // - CmdDecode, IBIDone.
      default:   proceed = 1'b1;
    endcase
  end

  always_comb begin
    // Handle only the transitions.
    // - the core logic is usually waiting on an external event.
    // - detection of the event is handled in the `proceed` logic above, the new `state_d` value
    //   is used only when `proceed` becomes asserted.
    state_d = state_q;
    unique case (state_q)
      // --- No activity; can disconnect and disable the Controller logic ---
      Inactive:     state_d = Idle;
      // --- Disabling; transitioning to `Inactive` ----
      Disabling:    state_d = Inactive;
      // --- Bus is idle; a command may be available but still awaiting a retry ---
      Idle:         state_d = direct_drive ? DirectDrv :
                               disable_now ? Disabling :
                                cmd_reject ? CmdDecErr :
                                 cmd_abort ? CmdDecAbt :
                              cmd_dispatch ? CmdBegin  :
                             start_request ? StartSDR
                                           : CmdBegin;  // Polling Targets has lowest priority.

      // TODO(#31304): We shall need to abandon all hope of another command descriptor at some
      // point; report stall conditions here in the event that we're waiting for another command
      // having not received a TOC, and avoid leaving the bus in HDR-DDR mode for too long.
      Continue:     state_d = CmdBegin;

      // --- Controller Role and Hot-Join Requests ---
      CRR,
      HotJoin:      state_d = nacked ? RepStSDR : StopSDR;

      // --- In-Band Interrupts ---
      IBICheck:     state_d = nacked ? RepStSDR : IBIRxData;
      IBIRxData:    state_d = IBIRxWait;
      IBIRxWait:    state_d = trx_rvalid_i ? ((autocmd_pending | disec_pending) ? RepStSDR
                                                                                : StopSDR)
                                           : IBIRxData;
      // --- Command/Response handling ---
      //
      // - validate the command and read from the DAT to discover the properties of the Target.
      CmdBegin:  state_d = DATCapt;
      DATCapt:   state_d = CmdDecode;
      CmdDecode: state_d = (cmd_dec_err | cmd_addr_blocked) ? CmdDecErr : dec_state_d;

      // HDR Restart.
      // TODO(#31304): The Controller must sit in this state for quite a while if the bus was idle,
      // monitoring SDA to ensure that nothing pulls it low (4.3.9.3).
      ReStHDR:   state_d = Idle;
      ExitHDR:   state_d = StopSDR;
      StartSDR:  state_d = CmdArb;
      // Arbitrable Address header allows IBI, CRR and HJ requests to gain control of the I3C bus.
      // TODO(#31304): If we're having to change into an HDR mode here, the address must be IBA.
      CmdArb:    state_d = WaitArb;
      // The Transceiver informs us of the outcome of the Arbitrable Address Header, and we must
      // respond promptly by sending an ACK/NACK request to the transceiver logic.
      //
      // TODO(#31304): If we lose arbitration at this point we must erase any state changes that
      // resulted from starting to work on this command. We must start afresh later. More generally
      // the lifetime and (re)initialization of the members of `cmd_state` needs consideration.
      WaitArb:  state_d = trx_arb_i.arb_lost ? SendAckb : WaitAckb;
      // Repeated Start (Sr) after using the I3C Broadcast Address to commence a Private Read/Write.
      RepStPriv: state_d = CmdAddr;

      // Common Command Code (CCC, and DEFB where required).
      // - CCC and [DEFB] sent as a single transceiver request.
      // - `data_len` describes any write data that follows this framing and precedes the Sr/P,
      //   but it may be zero so we may bypass the TxData state entirely.
      CCCFrame: state_d = xfer_state_d;

      // A non-arbitrable header never requires us to send ACK/NACK because there are no contenders.
      CmdAddr:  state_d = WaitAckb;

      // Awaiting Ack/Nack from the Target/Group.
      // - no ACK to 7'h7E (Error Type CE2) calls for the HDR Exit Pattern ahead of the STOP, to
      //   recover any Target that missed an earlier HDR Exit (I3C Basic v1.2, section 4.3.8.2.3).
      //   The NACK that ends an ENTDAA read phase is not an error (section 4.3.4.2).
      WaitAckb: state_d =        trx_arb_i.nack ? (nack_is_ce2 ? ExitHDR : StopSDR) :
                            cmd_state.ccc_phase ? CCCFrame :
                    (cmd_attrs.ddr & !curr_ddr) ? EnterDDR :
                // Start of ENTDAA read phase?
                (cmd_is_entdaa & cmd_attrs.rnw) ? RxDChar  :
         // Sr before Private Transfer, after 7'h7e?
         (cmd_attrs.addr_bcst & !cmd_attrs.ddr) ? RepStPriv : xfer_state_d;

      // Sending Ack/Nack to the Target when we lost arbitration, or did not contend.
      SendAckb: state_d = hotjoin_req ? HotJoin  :
                              ibi_req ? IBICheck : CRR;
      EnterDDR: state_d = CmdWord;
      CmdWord:  state_d = xfer_state_d;
      // TODO(#31304): Ensure that we send HC_ABORTED response with an appropriate data length.
      TxData:   state_d = (data_last | cmd_hci.aborting) ? (cmd_attrs.ddr ? TxCRC : phsend_state_d)
                                                         : TxData;
      RxData,  // TODO: RxWait causes a slight throughput loss; reconsider this.
      RxWait:   state_d = (data_last | cmd_hci.aborting) ? (cmd_attrs.ddr ? RxCRC : phsend_state_d)
                                                         : RxData;
      // ENTDAA Read phase.
      // - read device characteristics using Open Drain signaling; no T bits.
      RxDChar:  state_d = cmd_hci.aborting ? (cmd_attrs.toc ? StopSDR : RepStSDR) :
                                 data_last ? TxDAddr : RxDChar;
      // - write Dynamic Address and Parity using Open Drain signaling; no intervening Sr.
      TxDAddr:  state_d = WaitDAckb;
      // - ACK/NACK _without Handoff_ because it's not followed by push-pull writing.
      // TODO(#31304): Handle ACK/NACK response appropriately here. Early termination if nothing
      // else.
      WaitDAckb: state_d = phsend_state_d;

      TxCRC,
      RxCRC:    state_d = phsend_state_d;
      StopSDR:  state_d = Idle;
      RepStSDR: state_d = (trans_type == TransType_CmdDesc) ? (|cmd_state.reps_left ? CmdBegin
                                                                                    : Continue) :
                          (autocmd_pending | disec_pending) ? CmdBegin : Idle;
      // --- Command Failures ---
      CmdDecErr,
      CmdDecAbt:  state_d = Idle;

      // --- Target Reset operations ---
      TargRst:    state_d = TargRstSr;
      TargRstSr:  state_d = TargRstP;
      TargRstP:   state_d = Idle;

      // --- Direct-driving of pins by software ---
      DirectDrv:  state_d = direct_drive ? DirectDrv : ExitHDR;

      // --- Controller Abort ---
      Aborting:   state_d = Aborted;
      Aborted:    state_d = direct_drive ? DirectDrv :
                             disable_now ? Inactive  : Idle;

      // --- Fatal errors and any undefined state require a software reset ---
      ErrFatal:   state_d = ErrFatal;
      default:    state_d = ErrFatal;
    endcase
  end

  // Indicate to the controller state handling whether the Controller may be disconnected from
  // the bus; we must remain connected if there is an IBI in progress, for example.
  // - this means we've committed to entering `Inactive` and `i3c_controller_state` will deassert
  //   `enable_i` in the following cycle, leaving the FSM in `Inactive`.
  assign inactive_o = &{state_q == Idle, !direct_drive, disable_now};

  // TODO(#31304): Suspend when an error condition occurs.
  assign suspending_o = 1'b0;

  // Response to _Controller Abort_ request; in response to a Controller Abort request the FSM/
  // completely ceases operation including servicing of In-Band Interrupt requests.
  assign aborted_o = (state_q == Aborted);

  // Assert `TRANSFER_ERR` interrupt status when any transfer encounters an I3C error.
  assign transfer_failed_o = rsp_post & (rsp_status inside {ErrStatus_CRC,   ErrStatus_Parity,
                                                            ErrStatus_Frame, ErrStatus_AddrHeader});

  // Assert `TRANSFER_ABORT` interrupt status when any transfer is aborted (HCI 6.5.6).
  // TODO(#31304): This should probably be asserted once per abort request even if it leads to
  // multiple command descriptors/phases being aborted).
  assign transfer_aborted_o = rsp_post & (rsp_status == ErrStatus_HCAborted);

  // Not every command processed requires a read from the DAT, and additionally some of the DAT
  // reads are performed by the DAT cache rather than the FSM itself.
  logic datf_re;
  logic dat_re_q;

  // Command/Transfer handling.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      state_q           <= Inactive;
      i3c_first         <= 1'b1;
      trans_type        <= TransType_None;
      cmd_source        <= CmdSrc_HCI;
      cmd_hci           <= 'b0;
      cmd_state         <= 'b0;
      dat_re_q          <= 1'b0;
      dat_entry         <= 'b0;
      data_len          <= 'b0;
      bus_state.mode    <= XferMode_SDR0;
      bus_state.i2c     <= 1'b0;
      cmdq_lo_valid     <= 1'b0;
      cmdq_lo_data      <= '0;
      pio_bcst_addr_en  <= 1'b0;
    end else if (sw_reset_i) begin
      state_q           <= Inactive;
      i3c_first         <= 1'b1;
      trans_type        <= TransType_None;
      bus_state.mode    <= XferMode_SDR0;
      bus_state.i2c     <= 1'b0;
      cmdq_lo_valid     <= 1'b0;
      cmdq_lo_data      <= 'b0;  // Not logically required, just for the HCI `SOFT_RST` action.
      cmd_source        <= CmdSrc_HCI;
      cmd_hci           <= 'b0;
      cmd_state.started <= 1'b0;
      pio_bcst_addr_en  <= 1'b0;
    end else if (enable_i) begin
      if (proceed) begin  // The progress of the state machine is conditional.
        unique case (state_q)
          // Proceeding from `Idle` (no transfer in progress) or `Continue` (awaiting command
          // descriptor for the next phase) to `CmdBegin` means we have a command available to be
          // processed, even if we are merely rejecting it with an error.
          Idle, Continue: begin
            // Did we initiate this transfer?
            cmd_hci.available <= cmd_dispatch;
            trans_type        <= (cmd_dispatch | ~start_request) ? TransType_CmdDesc
                                                                 : TransType_Intr;
            cmd_source        <= cmd_dispatch ? CmdSrc_HCI : CmdSrc_Poll;
          end
          // DAT entry must be captured immediately (see `dat_re_q` below).
          // - note that we also wait here until the result from the previous command has been
          //   posted into the Response Queue.
          DATCapt: begin end
          // Now that we have the captured DAT entry available to complete the command decoding,
          // we can proceed
          CmdDecode: begin
            // Set up the default destination for received data and command response.
            // - this may need if we lose arbitration to an IBI request.
            unique case (cmd_source)
              CmdSrc_HCI:     cmd_state.rx_dest <= RxDest_Buf;
              CmdSrc_AutoCmd: cmd_state.rx_dest <= RxDest_IBI;
              // Polling and DISEC.
              default:        cmd_state.rx_dest <= RxDest_Null;
            endcase
            if (!cmd_state.started) begin
              cmd_state.dev_index <= cmd_attrs.dev_index;
              cmd_state.reps_left <= cmd_attrs.reps_left;
              cmd_state.retry_cnt <= cmd_attrs.retry_cnt;
              // DISEC and Auto-Command transfers occur after a Sr, to ensure that they commence
              // with a non-Arbitrable Address Header and nothing else can intervene.
              cmd_state.ccc_phase <= cmd_attrs.ccc_phase;
              // Multiple Command Descriptors may form a single CCC operation; a 'Stop' invalidates
              // the CCC state.
              cmd_state.ccc_valid <= cmd_state.ccc_valid & cmd_state.rep_start;
              cmd_state.retrying  <= 1'b0;
            end
            cmd_state.started <= 1'b1;
            // Deferring the `data_len` initialization until this state, where we wait until any
            // earlier response has been posted, means that the response-handling logic can just use
            // `data_len` directly.
            data_len <= cmd_attrs.data_len;
            if (cmd_attrs.attr == CmdAttr_InternalCtrl) begin
              // Only the HCI is able to raise Internal Control Commands, but all except the 'Target
              // Reset Leave' must be rejected whilst in the Critical Section (HCI 6.15.1.2), so
              // they must have no effect here.
              unique case (cmd_intn.mipi_cmd)
                MIPICmd_BroadAddrEnable: begin
                  if (!cmd_hci.rst_csect) pio_bcst_addr_en <= cmd_intn.mipi_reserved[12];
                end
                MIPICmd_TargRstPattern:
                  // Operation Type has already been validated.
                  unique case (i3c_reset_op_type_e '(cmd_intn.mipi_reserved[13:12]))
                    RstOpType_RSTACT: cmd_hci.rst_csect <= 1'b1;
                    RstOpType_Leave:  cmd_hci.rst_csect <= 1'b0;
                    default: begin end
                  endcase
                default: begin end
              endcase
            end
          end
          // When we've learned the outcome of any arbitration, the transfer type may need updating.
          WaitArb: if (trx_arb_i.arb_lost) begin
            trans_type <= TransType_Intr;
            // We need to reset `available` in order to retry it as soon as possible, but we do not
            // modify `started` or `retry_count` because that would erase the past history of this
            // command.
            cmd_hci.available <= 1'b0;
            // Set the data length to the maximum value so that we keep issuing SDR read requests
            // and we do not artificially limit the maximum length of the IBI payload.
            data_len <= 16'hffff;
          end
          // Arbitration was won in the Arbitrable Address Header signaling; collect ACK/NACK
          // response from the Target/Group.
          WaitAckb: begin
            // Once we've successfully issued the first I3C Broadcast Address we can transmit
            // faster.
            if (cmd_attrs.addr_bcst & ~trx_arb_i.arb_lost) i3c_first <= 1'b0;
          end
          IBICheck: begin
            // In response to an IBI request, we either:
            // (i)  accept the IBI and collect any payload data, or
            // (ii) issue a DISEC and discard the command response.
            cmd_state.rx_dest <= nacked ? RxDest_Null : RxDest_IBI;
          end
          CCCFrame: begin
            // Capture the CCC framing information.
            cmd_state.ccc_valid <= 1'b1;
            cmd_state.ccc       <= cmd_attrs.ccc;
            cmd_state.defb      <= cmd_attrs.defb;
            cmd_state.has_defb  <= cmd_attrs.has_defb;
          end
          // Track changes to the current bus mode.
          EnterDDR: begin
            bus_state.mode <= cmd_attrs.mode;
            bus_state.i2c  <= cmd_attrs.i2c;
          end
          ExitHDR: begin
            bus_state.mode <= XferMode_SDR0;
            bus_state.i2c  <= 1'b0;
          end
          // Count the transferred bytes.
          RxDChar, TxDAddr,  // ENTDAA read phase...
          RxData,  TxData: data_len <= next_len;  // ... and regular data transfers.
          // Track when we've generated a Repeated Start (Sr).
          // - used within CCC transfers to decide whether we're targeting a specific address.
          // - used with Private Transfers that have been commenced using the I3C Broadcast Address.
          RepStPriv,
          RepStSDR: begin
            cmd_state.rep_start <= 1'b1;
            cmd_state.ccc_phase <= 1'b0;
            // A Private Transfer commenced with the I3C Broadcast Address has ended any CCC.
            if (state_q == RepStPriv) cmd_state.ccc_valid <= 1'b0;
            if (trans_type == TransType_Intr) begin
              // To arrive here, either `disc_pending` or `autocmd_pending` must be asserted.
              cmd_source <= disec_pending ? CmdSrc_DISEC : CmdSrc_AutoCmd;
              cmd_state.ccc_valid <= 1'b0;
            end
          end
          StopSDR: begin
            cmd_state.rep_start <= 1'b0;
            // Commands may be retried a programmable number of times; note that we may have
            // responded to a request from a Target between retries of a command that has previously
            // been NACKed, hence the qualification with `trans_type`.
            if ((trans_type == TransType_CmdDesc) & nacked) begin
              cmd_state.retry_cnt <= cmd_state.retry_cnt - |cmd_state.retry_cnt;
              cmd_state.retrying  <= |cmd_state.retry_cnt;
              // The STOP ends the CCC, so a Direct CCC that is retried after its Target NACKed must
              // start again with its framing (S 7E/W CCC [DEFB] Sr DA/RnW).
              // (Only Direct GET CCCs are given retries.)
              if (&{|cmd_state.retry_cnt, ~cmd_state.ccc_phase, cmd_attrs.is_ccc}) begin
                cmd_state.ccc_phase <= 1'b1;
                cmd_state.reps_left <= cmd_state.reps_left + 'b1;
              end
            end
            // 'Stop' means that the CCC framing will have to be performed again if, for example,
            // we are retrying a transfer because the Target NACKed.
            cmd_state.ccc_valid <= 1'b0;
          end

          default: begin end
        endcase
        state_q <= state_d;
      end

      // End of the current phase within this command?
      if (phase_complete) begin
        unique case (trans_type)
          TransType_CmdDesc: begin
            // In those commands which access multiple DAT entries, the first phase is setup.
            if (!cmd_state.ccc_phase) cmd_state.dev_index <= cmd_state.dev_index + 'b1;
            // Advance to the next phase, if there is another. If not, this state doesn't matter.
            cmd_state.reps_left <= cmd_state.reps_left - 'b1;
            cmd_state.ccc_phase <= 1'b0;
          end
          // TODO(#31304): Expecting to handle other types here.
          default: begin end
        endcase
      end

      // Only read from the Command Queue when command processing is enabled.
      if (cmd_enabled & cmd_desc_rvalid_i) begin
        // Capture the first DWORD of the queued command.
        if (!cmdq_lo_valid)    cmdq_lo_data   <= cmd_desc_rdata_i;
        if (cmd_desc_rready_o) cmdq_lo_valid  <= !cmdq_lo_valid;
      end
      // When completing and dropping a command we must invalidate `cmd_state` to ensure there is
      // no persistent state from this command.
      if (cmd_complete) begin
        if (cmd_source == CmdSrc_HCI) cmd_hci.available <= 1'b0;
        cmd_state.started <= 1'b0;
        trans_type        <= TransType_None;
      end

      // Capture the DAT entry immediately (read data from DAT could be altered by software access).
      // - the request may be from command processing or from an IBI that requires the `AUTOCMD_`
      //   fields from the associated DAT entry.
      if (dat_re_q) dat_entry <= dat_rdata_i;

      // Remember whether a DAT read was performed.
      dat_re_q <= dat_re_o;

      // Abort handling.
      if (abort_now) cmd_hci.aborting <= 1'b1;
      else if (ctrl_abt_clr & (state_q == Aborted)) cmd_hci.aborting <= 1'b0;
    end
  end

  // Command completion states.
  wire cmd_sdr_done = state_q inside {StopSDR, RepStSDR};
  wire cmd_ddr_done = state_q inside {ReStHDR, ExitHDR};
  // - Completion does _not_ imply success, only that the Command Descriptor can be discarded and an
  //   outcome may be posted.
  // - in all completion states except `CmdDecErr`, `proceed` equals `trx_dready_i`; using the
  //   latter directly avoids a combinational loop through `proceed`, which in `DATCapt` depends
  //   upon the Response Queue accepting a write, and the shared buffer arbiter, which considers
  //   the read request from the Command Queue that `cmd_complete` drives.
  assign phase_complete = &{cmd_sdr_done | cmd_ddr_done,
                          ~|cmd_state.retry_cnt || !nacked,  // Retries in response to Nack.
                            trx_dready_i};                   // State transition (see above).
  wire cmd_trans_done = phase_complete & ~|cmd_state.reps_left;  // Iteration within CCC commands.
  // - An Internal Control command is complete once decoded, if it only modifies the Controller
  //   state, or once the transceiver takes up the Target Reset Pattern.
  wire icc_done = (trans_type == TransType_CmdDesc) &
                 |{&{state_q == CmdDecode, cmd_attrs.attr == CmdAttr_InternalCtrl, state_d == Idle},
                   (state_q == TargRst) & trx_dready_i};
  // - Any transfer such as an IBI request that does involve a Command Descriptor shall be excluded.
  // - Note: this _does_ include non-HCI sources, however.
  assign cmd_complete = (trans_type == TransType_CmdDesc) &
                       |{cmd_trans_done,
                        icc_done,                        // Internal Control command.
                        (state_q == CmdDecErr),          // Command rejected during decoding.
                        (state_q == CmdDecAbt)};         // Command rejected during Abort handling.

  // Reading of commands; we use the FIFO output directly for the upper half of the Command
  // Descriptor, so it is consumed upon completion of the command.
  // - ensure that we don't lose Command Descriptor words when the Controller logic is disabled.
  wire cmd_hci_complete = (cmd_source == CmdSrc_HCI) & cmd_complete;
  assign cmd_desc_rready_o = &{enable_i, cmd_enabled, cmd_hci_complete | ~cmdq_lo_valid};

  // Retrying of commands that received a NACK.
  // - the I3C Basic specification describes a single retry for Direct GET CCCs (4.3.7.2.3) but it
  //   does not stipulate the time interval before retrying.
  // - the HCI specification permits up to 3 retries on a per-Target basis (section 8.1) for Private
  //   Read/Write transfers.
  // - we use the same interval timer for both cases, but don't start the timer if we're giving up.
  assign cmd_nacked_o = &{state_q == WaitAckb, trx_avalid_i, trx_arb_i.nack, |cmd_state.retry_cnt};

  // Report an excess NACK count for an attempted Command transfer.
  assign cmd_nack_excess = &{trans_type == TransType_CmdDesc, cmd_trans_done, nacked};

  // Reading of data from the Tx buffer.
  // TODO(#31305): Availability check required....must abort transfer if buffer underruns.
  assign txbuf_rready_o = &{cmd_attrs.attr != CmdAttr_ImmTransfer, state_q == TxData, trx_dready_i};

  // Reverse the order of the bytes within the supplied data word.
  function automatic logic [DataWidth-1:0] revb(logic [DataWidth-1:0] wdata);
    for (int unsigned ib = 0; ib < DataWidth; ib += 8) begin
      revb[DataWidth - ib - 8 +: 8] = wdata[ib +: 8];
    end
  endfunction

  // Reverse the order of the half-words (16 bits) within the supplied data word.
  function automatic logic [DataWidth-1:0] revh(logic [DataWidth-1:0] wdata,
                                                logic      [Log2DW:0] bits_left);
    // We may need to pad the final half-word with a 0 byte; half-words are transmitted as
    // big endian, though, so the final (non-existent) byte is bits [7:0] of the half-word.
    for (int unsigned ib = 0; ib < DataWidth; ib += 16) begin
      // HDR-DDR 'Data Word's transmit the first byte within the MSBs.
      revh[DataWidth - ib - 16 +: 16] = {wdata[ib +: 8],
                                         wdata[ib + 8 +: 8] & {8{ib + 8 < bits_left}}};
    end
  endfunction

  // Tx data does not need decomposing into smaller requests, but it does need twizzling.
  // - HDR-DDR data is sent as 16-bit quantities, with the least significant part of the DWORD
  //   sent first, and we need to introduce zeros for any final padding byte.
  // - SDR data is sent as 8-bit quantities with the LSB going first, so this is a simple byte swap.
  logic [DataWidth-1:0] tx_data_pre;
  always_comb begin : gen_tx_data
    // The data for transmission may come from the Command Descriptor itself if short enough.
    tx_data_pre = txd_imm ? {cmd_imm.data_byte_4, cmd_imm.data_byte_3,
                             cmd_attrs.has_defb ? cmd_imm.data_byte_3 : cmd_imm.data_byte_2,
                             cmd_attrs.has_defb ? cmd_imm.data_byte_2 : cmd_imm.data_byte_1} :
                  txd_daa ? {24'b0, dat_entry.dynamic_address[22:16], 1'b0}  // Single byte DA.
                          : txbuf_rdata_i;  // Usual case.

    // Move the 8- or 16-bit units into the correct order for transmission by the Transceiver.
    // - MSB is driven onto the I3C bus first.
    // - CCC logic shall expect the data in the same format as the Transceiver.
    if (cmd_attrs.ddr) begin : ddr_data
      logic [Log2DW-3:0] bytes_left;
      // Calculate the number of bytes remaining, since we may need to pad with a zero byte.
      bytes_left = data_last ? data_len[2:0] : 3'b100;
      tx_data = revh(tx_data_pre, {bytes_left, 3'b0});
    end else tx_data = revb(tx_data_pre);
  end

  // DAT reads are also required, but not for all phase of all Command Descriptors.
  assign datf_re = &{cmd_source inside {CmdSrc_HCI, CmdSrc_AutoCmd},  // ... not DISEC or Polling.
                     state_q == CmdBegin, proceed, cmd_attrs.dat_read};

  // Reads from the Device Address Table (DAT) occur for most Commands, but may also occur in
  // response to In-Band Interrupt and Controller-Role Requests.
  // - since all of these are mediated by the FSM there is no need to worry about collisions.
  wire datc_re;
  assign dat_re_o  = datf_re | datc_re;  // Two sources: FSM and Cache.
  assign dat_idx_o = datc_re ? datc_idx : cmd_attrs.dev_index;

  // Writes to the Device Characteristics Table (DCT) occur only during ENTDAA processing.
  // - since the DCT TABLE_INDEX field must be `hwext` it is implemented here.
  logic                dct_rewind;  // Rewind to the start of the current DCT entry?
  logic                dct_commit;  // Commit this DCT entry by advancing the index?
  logic                dct_wupper;  // Upper half of DCT entry to be written next?
  logic [DCTAddrW-1:0] dct_idx;
  // Wraparound of the DCT TABLE_INDEX may occur but the Driver software must handle that.
  wire  [DCTAddrW-1:0] dct_idx_next = dct_idx + 'b1;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      dct_idx     <= 'b0;
      dct_wupper  <= 'b0;
    end else if (sw_reset_i) begin
      dct_idx     <= 'b0;  // Must reset this because it is software-visible in the HCI registers.
      dct_wupper  <= 1'b0;
    end else begin
      // The DCT index may be incremented by hardware or written by software.
      // - comparison here handles non-2^n entries.
      // - not gated with `enable_i` because software accesses the `dct_idx` register field and
      //   could do so whilst the Controller is not enabled.
      if (dct_commit) dct_idx <= (dct_idx_next >= NumDCTEntries) ? 'b0 : dct_idx_next;
      else if (dct_idx_qe_i) dct_idx <= dct_idx_q_i;  // Initialization by software.
      // It takes two write operations from the hardware to complete a DCT entry.
      if (|{dct_we_o, dct_commit, dct_rewind}) begin
        dct_wupper <= ~|{dct_wupper | dct_commit | dct_rewind};
      end
    end
  end
  // Current index into the Device Characteristics Table.
  assign dct_idx_o = dct_idx;

  // ---------------------------------- Request generation -----------------------------------------

  // If this is still our first attempt without an ACK, or it's a GETSTATUS polling transfer,
  // we drive an I3C Broadcast Address header at I2C FM speed so that I3C-capable devices receive
  // the traffic and know to disable their spike filters.
  wire i3c_iba_fm = (cmd_source == CmdSrc_Poll && reg2hw_i.bus_control.poll_fm_timing.q) ||
                    i3c_first;

  // Generate request to the transceiver logic; this is a purely combinational module that
  // constructs the request from the current FSM state and the data to be transferred.
  i3c_ctrl_req_gen #(
    .ClkFreq   (ClkFreq),
    .DataWidth (DataWidth),
    .NumBlocked(NumBlocked)  // Number of blocked address settings supported.
  ) u_req_gen (
    // Configuration.
    .reg2hw_i       (reg2hw_i),

    // Blocked addresses.
    .addr_blocked_i (addr_blocked_i),
    .mask_blocked_i (mask_blocked_i),

    // The current FSM state.
    .state_i        (state_q),

    // Information about the current Command Descriptor and transfer.
    .trans_type_i   (trans_type),
    .cmd_state_i    (cmd_state),
    .cmd_attrs_i    (cmd_attrs),
    // Additional state-specific information.
    .i3c_iba_fm_i   (i3c_iba_fm),
    .send_nack_i    (nacked),
    .xfer_mode_i    (ibi_xfer_mode),

    // Data transmission.
    .tx_data_i      (tx_data),
    .data_last_i    (data_last),
    .dlen_i         (dlen),

    // Timing parameters; target- and transfer-invariant.
    .tcas_d2_o      (tcas_d2_o),
    .tcbp_d2_o      (tcbp_d2_o),

    // Request to the transceiver logic.
    .trx_dvalid_o   (trx_dvalid_o),
    .trx_dreq_o     (trx_dreq_o)
  );

  // -------------------------------------- Data reception -----------------------------------------

  logic rx_data_accepted, rxbuf_wdata_accepted, ibi_data_accepted;
  logic rx_wvalid_q;
  logic [DataWidth-1:0] rx_data_q;
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rx_data_len <= '0;
      rx_wvalid_q <= 1'b0;
      rx_data_q   <= '0;
    end else if (sw_reset_i) rx_wvalid_q <= 1'b0;
    else if (enable_i) begin
      // TODO(#31304): Is this check sufficient/appropriate?
      if ((state_q == DATCapt) & !rsp_info.pending) begin
        rx_data_len <= '0;
      end else begin
        // TODO(#31304): Consider more carefully the use of `cmd_state` here.
        unique case ({cmd_hci.available, cmd_attrs.attr})
          {1'b1, CmdAttr_AddrAssignment}: begin
            // The `data_length` field of the posted response indicates only whether there _may_ be
            // other devices in need of a dynamic address. Zero indicates that the command did not
            // manage to assign all `dev_count` addresses (HCI 8.4.1.1).
            rx_data_len   <= {15'b0, ~|cmd_state.reps_left};
          end
          // Read data is steered to either the Rx Buffer or the IBI Data Buffer.
          default: begin
            if (trx_rdvalid_i | rx_wvalid_q) begin
              rx_wvalid_q <= (rx_wvalid_q & ~rx_data_accepted)  // Older data still pending.
                           | (trx_rdvalid_i & (rx_wvalid_q | ~rx_data_accepted));  // New data.
           end
            // Keep old data rather than accept new, to avoid corrupting the transmitted data,
            // but we must be sure to update `rx_data_len` even if the combinationally-forwarded
            // data is accepted immediately.
            if (trx_rdvalid_i & (rx_data_accepted | ~rx_wvalid_q)) begin
              rx_data_len <= rx_next_len;
              rx_data_q   <= rx_data;
            end
          end
        endcase
      end
    end
  end

  // Writing into the DCT of Target properties that were read during Dynamic Address Assignment.
  // - writing may proceed safely even though we have not yet received and validated all data;
  //   committing the entry (advancing the index) shall occur only once the command has succeeded.
  assign dct_commit  = dct_we_o & dct_wupper;
  // Rewind to the start of the current DCT entry, ready for handling a new Target during ENTDAA.
  assign dct_rewind  = state_q inside {CmdArb, CmdAddr};
  assign dct_we_o    = cmd_is_entdaa & trx_rdvalid_i;
  assign dct_wmask_o = dct_wupper ? 9'h1f0 : 9'h00f;
  always_comb begin
    dct_wdata_o.pid_hi = trx_rdata_i.rdata;
    dct_wdata_o.bcr    = trx_rdata_i.rdata[15:8];
    dct_wdata_o.dcr    = trx_rdata_i.rdata[7:0];
    dct_wdata_o.pid_lo = trx_rdata_i.rdata[31:16];
    // The HCI specification says that the `DYNAMIC_ADDRESS` field (HCI 8.2) includes the parity
    // bit but it does not specify its location. The MIPI Alliance driver does not use this
    // field, and we're supposing it has the same format as the corresponding DAT field, rather
    // than the transmission bit order within the ENTDAA operation.
    //
    // TODO(#31304): Is there a way to resolve this so that driver software need not be adapted?
    dct_wdata_o.dynamic_address = {dat_entry.dynamic_address[23],      // Parity bit
                                   dat_entry.dynamic_address[22:16]};  // Dynamic address
  end

  // Conversion of read data from I3C transmission order to Little Endian DWORDs.
  always_comb begin
    rx_data = '0;
    if (trx_rdata_i.ddr) begin
      // Data Words carry the first byte in the MSBs. The LSBs may be unused for the final word.
      rx_data = {(rx_len > 'h2) ? {trx_rdata_i.rdata[7:0],   trx_rdata_i.rdata[15:8]}  : 16'b0,
                 (rx_len > 'h2) ? {trx_rdata_i.rdata[23:16], trx_rdata_i.rdata[31:24]}
                                : {trx_rdata_i.rdata[7:0],   trx_rdata_i.rdata[15:8]}};
    end else begin
      // Bytes were shifted into the buffer from the LSB, left-shifting, so the first byte
      // received (which should be in the LSB of the output word) will be in the highest used
      // bits presently; exactly where depends upon the number of bytes received.
      unique case (rx_len[1:0])
        2'b00:   rx_data = {trx_rdata_i.rdata[7:0],   trx_rdata_i.rdata[15:8],
                            trx_rdata_i.rdata[23:16], trx_rdata_i.rdata[31:24]};
        2'b01:   rx_data = {24'b0, trx_rdata_i.rdata[7:0]};
        2'b10:   rx_data = {16'b0, trx_rdata_i.rdata[7:0], trx_rdata_i.rdata[15:8]};
        default: rx_data = {8'b0,  trx_rdata_i.rdata[7:0], trx_rdata_i.rdata[15:8],
                                   trx_rdata_i.rdata[23:16]};
      endcase
    end
  end

  // -------------------------------- Steering of Read Data ----------------------------------------
  //
  // Note: the write strobe remains asserted until the data is accepted; the shared message buffer
  // cannot always accept write data immediately even if there is space available for the data.
  //
  // To be slightly more robust against data loss, we provide a combinational path; remembering to
  // prioritize the older data word (truncate rather than corrupt the data).

  // Write the data into the Rx Buffer.
  assign rxbuf_wvalid_o       = (cmd_state.rx_dest == RxDest_Buf) & (rx_wvalid_q | trx_rdvalid_i);
  assign rxbuf_wdata_o        = rx_wvalid_q ? rx_data_q : rx_data;  // Keep older data.
  assign rxbuf_wdata_accepted = rxbuf_wvalid_o & rxbuf_wready_i;

  // We also need to support writing into the IBI data buffer.
  assign ibi_data_wvalid_o    = (cmd_state.rx_dest == RxDest_IBI) & (rx_wvalid_q | trx_rdvalid_i);
  assign ibi_data_wdata_o     = rx_wvalid_q ? rx_data_q : rx_data;  // Keep older data.
  assign ibi_data_accepted    = ibi_data_wvalid_o & ibi_data_wready_i;

  assign rx_data_accepted     = rxbuf_wdata_accepted | ibi_data_accepted;

  // TODO(#31305): We should also report data loss somehow; the following are the raw events but
  // we shall need to record these using sticky status bits.
  wire rxbuf_data_loss = &{cmd_state.rx_dest == RxDest_Buf, rx_wvalid_q, trx_rdvalid_i,
                          ~rxbuf_wready_i};
  wire ibi_data_loss   = &{cmd_state.rx_dest == RxDest_IBI, rx_wvalid_q, trx_rdvalid_i,
                          ~ibi_data_wready_i};

  // ------------------------------------ Response construction ------------------------------------

  // Response to Driver.
  i3c_xfer_rsp_t rsp;
  logic rsp_write_q;
  assign rsp_desc_wvalid_o = rsp_write_q;
  assign rsp_desc_wdata_o  = rsp;

  // Final response for this transfer received from the transceiver?
  // - this response indicates the success/failure of the transfer, including any error information.
  // - do not create a response for an IBI payload read.
  wire rsp_received = (cmd_state.rx_dest == RxDest_Buf) & trx_rvalid_i;
  wire rsp_success = (trx_rsp_i.err_status == ErrStatus_SUCCESS);
  assign rsp_post = rsp_info.pending & |{rsp_received & rsp_info.wroc,  // From transceiver.
                                         rsp_received & !rsp_success,   // All errors are posted.
                                         rsp_info.dec_err,              // From command decode.
                                         rsp_info.dec_abt,              // From command aborting.
                                         rsp_info.nack_det,             // From command execution.
                                         rsp_info.icc};                 // Internal Control command.
  // Responses may be dropped for a couple of reasons:
  // - Write transfer succeeded and `WROC` was not set.
  // - Transfer was internally generated (Polling, DISEC or Auto-Command).
  wire rsp_drop = &{rsp_info.pending, trx_rvalid_i,
                    (rsp_success & !rsp_info.wroc) | (cmd_state.rx_dest != RxDest_Buf)};

  assign rsp_posted = rsp_desc_wvalid_o & rsp_desc_wready_i;

  // Response status being posted.
  assign rsp_status = rsp_info.dec_abt  ? ErrStatus_HCAborted    :
                      rsp_info.dec_err  ? ErrStatus_NotSupported :
                      rsp_info.nack_det ? ErrStatus_NACK         :
                      rsp_info.icc      ? ErrStatus_SUCCESS      : trx_rsp_i.err_status;

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      rsp_write_q <= 1'b0;
      rsp         <= '0;
    end else if (sw_reset_i) rsp_write_q <= 1'b0;
    else if (enable_i) begin
      rsp_write_q <= (rsp_post | rsp_write_q) & ~rsp_desc_wready_i;
      if (rsp_post) begin
        rsp.err_status  <= rsp_status;
        rsp.tid         <= rsp_info.tid;
        rsp.reserved    <= 'b0;  // Not used; pacify synthesis.
        // TODO(#31304): The reported `DATA_LENGTH` field may presently be incorrect for reads that
        // suffer data loss, or writes that are terminated early.
        rsp.data_length <= (rsp_info.nack_det | ~rsp_info.rnw) ? data_len :  // From the command.
                                                 trx_rdvalid_i ? rx_next_len : rx_data_len;
      end
    end
  end

  // Construction of the next response to post.
  rsp_info_t rsp_next;
  always_comb begin : gen_rsp_next
    logic cmd_acked, dec_err1, dec_abt, dec_err2;
    logic final_phase, bcst_priv;

    // A new response cannot coincide with the posting or dropping of the previous one because
    // the FSM waits in `DATCapt` until the previous response has been handled.
    rsp_next = rsp_info;
    if (rsp_posted | rsp_drop) rsp_next.pending = 1'b0;

    // Command Aborting takes precedence over stage 2 command decoding error, but not stage 1
    // because if stage 1 checks fail we can't trust the TOC field.
    dec_err1 = &{state_q == Idle, !direct_drive, !disable_now, cmd_reject};
    dec_abt  = &{state_q == Idle, !direct_drive, !disable_now, cmd_abort} | (state_q == CmdDecAbt);
    dec_err2 =  (state_q == CmdDecErr);

    cmd_acked = &{state_q == WaitAckb, trx_avalid_i, !trx_arb_i.nack};
    // Is this acknowledgement for the final phase of the command?
    final_phase = ~|cmd_state.reps_left;
    // Is this acknowledgement for the Arbitrable I3C Broadcast Address of a Private SDR transfer?
    bcst_priv = &{cmd_attrs.addr_bcst, ~cmd_attrs.is_ccc, ~cmd_attrs.ddr};

    if (|{cmd_acked & final_phase & ~bcst_priv, dec_err1, dec_abt, dec_err2, cmd_nack_excess,
          icc_done}) begin
      rsp_next.pending  = 1'b1;
      rsp_next.dec_err  = dec_err1 | (dec_err2 & ~dec_abt);
      rsp_next.dec_abt  = dec_abt & ~dec_err1;
      rsp_next.nack_det = cmd_nack_excess;
      // An Internal Control command has no WROC field and is always answered.
      rsp_next.icc      = icc_done;
      // Write Response On Completion; Response Status required?
      // - responses are optional only for successful write transfers.
      rsp_next.wroc     = cmd_attrs.wroc | cmd_attrs.rnw | icc_done;
      rsp_next.rnw      = cmd_attrs.rnw & ~icc_done;  // Read not Write transfer.
      rsp_next.tid      = cmd_attrs.tid;  // Transaction ID from the Command Descriptor.
    end
  end

  // The transceiver always posts a response to us, so that we know that we can safely proceed
  // to the next command. The `wroc` (Write Response on Completion) field indicates whether we are
  // required to post to the Response Queue.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) rsp_info <= '0;  // Clears `pending`.
    else if (sw_reset_i) rsp_info.pending <= 1'b0;  // This is all we need to reset.
    else if (enable_i) rsp_info <= rsp_next;
  end

  // TODO(#31304): Presently always able to receive a response; this indication is important in
  // permitting the transceiver to proceed after reporting an error condition.
  assign trx_rready_o = 1'b1;

  // ------------------------------------- In-Band Interrupts --------------------------------------

  // Writing into the IBI Status Descriptor FIFO or IBI Data Queue.
  // - together these form the IBI_PORT of the HCI.
  wire  ibi_init  = (state_q == WaitArb);  // Initialize the IBI segment tracking.
  wire  ibi_write = (state_q == IBIRxWait) & trx_rdvalid_i;  // Single cycle assertion.
  wire  ibi_rlast = trx_rdata_i.rlast;  // Have we received the final byte of the IBI Payload?
  logic ibi_segmax;  // Does the current write terminate the IBI Data Segment?

  // Software may request notification when an IBI, CRR or HJ is rejected by the Controller.
  always_comb begin
    unique case (state_q)
      // Hot-Join and CRR carry no data bytes and are transient states.
      HotJoin:  ibi_capt_crr_hj = reg2hw_i.ibi_notify_ctrl.notify_hj_rejected.q  | !nacked;
      CRR:      ibi_capt_crr_hj = reg2hw_i.ibi_notify_ctrl.notify_crr_rejected.q | !nacked;
      // IBI (usually) carries a data payload and an ACKed IBI writes the status descriptor later.
      IBICheck: ibi_capt_crr_hj = reg2hw_i.ibi_notify_ctrl.notify_ibi_rejected.q;
      default:  ibi_capt_crr_hj = 1'b0;
    endcase
  end

  // TODO(#31304): We need to wend the Broadcast CCCs into the IBI logic, when Standby Controller
  // operation is supported.
  assign stby_bcst_wready_o = 1'b1;
  // Proposed IBI Status Descriptor.
  i3c_ibi_status_t ibi_stat_desc;
  i3c_ibi_status_e ibi_status_type;
  // Auto-Command Read data may optionally be reported separately (HCI Table 18).
  assign ibi_status_type = (trans_type == TransType_Intr ||
                            !autocmd_separate) ? IBIStatus_Regular : IBIStatus_AutoCmdRead;

  // Construction of IBI Status Descriptor during IBI reception.
  always_comb begin
    // Zeroes the `reserved` field, `ts` (No timestamp information) and `chunks` (DMA Mode only).
    ibi_stat_desc = '0;
    ibi_stat_desc.status_type = ibi_status_type;
    // Address and RnW indication from the IBI, CRR or HJ request.
    // - the least significant bit indicates `1` for a real IBI, `0` for CRR or HJ request.
    ibi_stat_desc.ibi_id = {trx_arb_i.addr, trx_arb_i.ibi};
    unique case (ibi_status_type)
      // This applies to IBI, CRR and HJ, as well as any rejection of such for which notification
      // has been requested via `IBI_NOTIFY_CTRL`.
      IBIStatus_Regular,
      // Auto-Command Read data is handled in the same way.
      IBIStatus_AutoCmdRead: begin
        // Hot-Join requests do not consult the DAT cache and cannot be rejected.
        ibi_stat_desc.ibi_sts     = nacked;
        // CRR and Hot-Join requests shall always return 1'b0 for these two fields (HCI 8.6.3).
        ibi_stat_desc.error       = (trx_rsp_i.err_status != ErrStatus_SUCCESS) & ~ibi_capt_crr_hj;
        ibi_stat_desc.last_status = ibi_rlast & ~ibi_capt_crr_hj;
      end
      // Notes: IBIStatus_StbyCrBastCCC required when Controller Role Handoff is implemented.
      // - IBI Credit Counter and Scheduled Command Execution Reports are presently not implemented.
      default: begin end
    endcase
  end

  // To maintain consistent IBI state, the logic must be reset if either of the constituent FIFOs
  // is reset.
  wire ibi_sw_reset = |{sw_reset_i, fifo_rst_i[FIFO_IBIQ], fifo_rst_i[FIFO_IBIStD]};

  // Modified descriptor, with DATA_LENGTH completed appropriately.
  i3c_ibi_status_t mod_stat_desc;

  // Controller-side tracking of In-Band Interrupt Status Descriptors.
  //
  // - alongside the IBI Data Buffer there is also a queue of IBI Status Descriptors.
  // - the status descriptors are conveyed through a separate logical FIFO in the message buffer
  //   because they can only be created after the described data has been written into the buffer.
  // - on the HCI/Driver side, a single logical port reads from the appropriate FIFO, interleaving
  //   the status descriptors and the described data DWORDs.
  // - as of HCI v1.2 the IBI queue also carries notifications of other events, not just IBIs.
  i3c_controller_ibi #(.Log2DBW(Log2DBW)) u_ibi (
    // Clock and reset.
    .clk_i            (clk_i),
    .rst_ni           (rst_ni),

    .enable_i         (enable_stby_i),

    // Software reset to the FIFO.
    .sw_reset_i       (ibi_sw_reset),

    // Configuration.
    .ibi_status_size_i(reg2hw_i.ibi_config.size_val.q),
    .data_seg_size_i  (reg2hw_i.queue_thld_ctrl.ibi_data_segment_size.q),

    // Indication of whether the current write terminates an IBI Data Segment.
    .last_o           (ibi_segmax),

    // Writes into the IBI Status Descriptor FIFO and IBI Data Queue.
    .init_i           (ibi_init),
    .write_i          (ibi_write),
    .wlen_i           (rx_len),
    .wstat_desc_i     (ibi_stat_desc),

    // Modified IBI Status Descriptor to be written into the FIFO.
    .stat_desc_o      (mod_stat_desc)
  );

  // IBI Status Descriptor written into the queue?
  wire ibi_stat_accepted = ibi_stat_wvalid_o & ibi_stat_wready_i;

  // Response available to IBI Payload collection?
  // TODO: This depends on Auto-Command and coalescing behavior now.
  wire ibi_response = (state_q == IBIRxWait) & trx_rvalid_i;  // Single-cycle assertion.

  // Capturing an IBI Status Descriptor?
  // - if capturing is the result of the IBI Data Segment reaching its maximum permissible length,
  //   we do not yet know how to complete its fields; committing must be deferred.
  // - CRR and Hot-Join requests have no data and are captured and committed without delay.
  wire ibi_stat_capture = |{(ibi_write & (ibi_segmax | ibi_rlast)), ibi_response, ibi_capt_crr_hj};
  i3c_ibi_status_t ibi_stat_desc_q;
  logic ibi_stat_captured_q;
  logic ibi_stat_wvalid_q;
  assign hj_crr_captured = ibi_stat_captured_q;

  // Commit to writing an IBI Status Descriptor now that its contents are known; in particular we
  // know how `LAST_STATUS`, `ERROR` and `IBI_STS` should be populated.
  wire ibi_stat_commit = (ibi_stat_captured_q & (trx_rdvalid_i | ibi_capt_crr_hj)) | ibi_response;
  wire ibi_stat_last = trx_rvalid_i;

  // Capture the IBI Status Descriptor.
  //
  // Should we NACK an IBI request if there is no slot available for a status descriptor?
  // TODO(#31304): Check the semantics of IBI NACK. Normally the Controller is required to send
  // `DISEC` afterwards which means that retrying will not occur, so perhaps it's a bit
  // heavy-handed.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      ibi_stat_captured_q <= 1'b0;
      ibi_stat_wvalid_q   <= 1'b0;
      ibi_stat_desc_q     <= '0;
    end else if (ibi_sw_reset) begin
      ibi_stat_captured_q <= 1'b0;
      ibi_stat_wvalid_q   <= 1'b0;
    end else if (enable_stby_i) begin
      if (ibi_stat_commit & !ibi_stat_wfull_i) begin
        ibi_stat_wvalid_q <= 1'b1;
      end else if (ibi_stat_accepted) begin
        ibi_stat_wvalid_q <= 1'b0;
      end
      // Committing takes precedence over capture when they coincide at the end of an IBI
      // collection; we do not wish to start another descriptor after that.
      if (ibi_stat_capture | (ibi_stat_commit & !ibi_stat_captured_q)) begin
        ibi_stat_desc_q <= mod_stat_desc;
      end
      if (ibi_stat_commit) begin
        ibi_stat_desc_q.last_status <= ibi_stat_last;
        ibi_stat_captured_q <= 1'b0;
      end else if (ibi_stat_capture) begin
        ibi_stat_captured_q <= 1'b1;
      end
    end
  end
  assign ibi_stat_wvalid_o = ibi_stat_wvalid_q;
  assign ibi_stat_wdata_o  = ibi_stat_desc_q;

  // TODO(#31305): We should also report data loss somehow.
  // wire ibi_stat_loss = ;

  // ----------------------------------------- DAT Cache -------------------------------------------

  // DAT cache searching.
  // - searches are performed in response to IBI/CRR requests and in the processing of Controller
  //   Role Handoff commands.
  logic [6:0] datc_addr;
  // TODO(#31304): CRR Handoff MIPI internal comand needs DAT Cache access too.
  assign datc_req  = &{state_q == WaitArb, trx_avalid_i, trx_arb_i.arb_lost};
  assign datc_addr = datc_req ? trx_arb_i.addr : cmd_intn.mipi_reserved[18:12];

  // Arbitration verdict, when DAT Cache is used for IBI/CRR lookups.
  // - since the DAT may not describe all devices we opt (in `i3c_dat_cache`) to reject IBI/CRR
  //   requests for a device not described, and for IBI issue a `DISEC`.
  // - this avoids us wasting bus bandwidth and perhaps makes us a bit more resilient, but it is
  //   also impossible to perform the 'Auto-Command' check if we have no DAT entry.
  // - the software driver can always be informed of the rejection via `IBI_NOTIFY_CTRL`.
  assign trx_aready_o = trx_avalid_i & (datc_gnt | ~trx_arb_i.arb_lost);
  // TODO(#31308) Controller Role Requests are always rejected, pending Handoff implementation.
  // - HC_CONTROL is `hwext`, so use `d`.
  assign arb_nack = (ibi_req ? ibi_reject : hc_control_i.hot_join_ctrl.d) | cr_role_req;

  i3c_dat_cache #(
    .NumDATEntries  (NumDATEntries),  // Number of entries in the DAT.
    .CacheSize      (DATCacheSize)    // Maximum number of cached entries.
  ) u_dat_cache(
    // Clock and reset.
    .clk_i        (clk_i),
    .rst_ni       (rst_ni),

    // Driver updates to cache entries.
    .we_i         (sw_datc_we_i),
    .widx_i       (sw_datc_widx_i),
    .wdata_i      (sw_datc_wdata_i),

    // Read access.
    .re_i         (datc_req),
    .rgnt_o       (datc_gnt),
    .raddr_i      (datc_addr),
    .rhit_o       (datc_hit),
    .ridx_o       (datc_idx),
    .ibi_payload_o(ibi_payload),
    .ibi_reject_o (ibi_reject),
    .crr_reject_o (crr_reject),
    .xfer_mode_o  (xfer_mode)
  );

  // If we're accepting an IBI, we must read from the associated DAT entry.
  assign datc_re = &{datc_req, datc_gnt, ibi_payload, ~ibi_reject};

  // Retain the verdict of a DAT search that was performed as a result of an IBI or CRR winning
  // arbitration or the response to our attempted transfer.
  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      nacked        <= 1'b0;
      ibi_xfer_mode <= XferMode_SDR0;
    end else if (enable_i) begin
      if (datc_req & datc_gnt) begin
        // Capture the information read from the DAT cache.
        nacked        <= arb_nack;
        ibi_xfer_mode <= xfer_mode;
      end else if ((state_q == WaitAckb) & trx_avalid_i) begin
        // Record whether the attempted transfer received an ACK or NACK response; we need this
        // information later, to ascertain whether the command should yet be completed.
        nacked        <= trx_arb_i.nack;
      end
    end
  end

  // TODO(#31305): Error-related interrupts yet to be implemented.
  assign intr_hc_o = '0;

  // The heart beat signal must be pulsed sufficiently often to present a timeout expiring; it
  // shall be held only in a steady state when the Controller logic is not enabled.
  assign heart_beat_o = ~enable_i;  // TODO(#31307) So this is obviously temporary.

  // -------------------------------- Debug Extended Capability ------------------------------------

  // - translate our FSM state information into the HCI-defined states.
  // - this mapping cannot be perfect due to implementation details but it's close.
  always_comb begin
    unique case (state_q)
      StartSDR:  bcl_tfr_ststat_o = BCLState_Start;
      RepStSDR:  bcl_tfr_ststat_o = BCLState_Restart;
      StopSDR:   bcl_tfr_ststat_o = BCLState_Stop;
      CmdWord:   bcl_tfr_ststat_o = BCLState_HDR;
      TxData:    bcl_tfr_ststat_o = BCLState_Wr;
      RxData,
      RxWait:    bcl_tfr_ststat_o = BCLState_Rd;
      CmdAddr:   bcl_tfr_ststat_o = cmd_attrs.addr_bcst ? (cmd_attrs.rnw ? BCLState_BcastRead
                                                                         : BCLState_BcastWrite)
                                                        : BCLState_Addr;
      CmdArb,
      WaitArb:   bcl_tfr_ststat_o = cmd_attrs.addr_bcst ? (cmd_attrs.rnw ? BCLState_BcastRead
                                                                         : BCLState_BcastWrite)
                                                        : (trx_arb_i.arb_lost ? BCLState_IBIAdrRead
                                                                              : BCLState_Addr);
      // TODO(#31307): This needs updating once the revised CCC handling has stabilized.
      // It's probably supposed to show CCC throughout the CCC transfer?
      CCCFrame:  bcl_tfr_ststat_o = (cmd_attrs.attr == CmdAttr_AddrAssignment) ? BCLState_DAA
                                                                               : BCLState_CCC;
      CRR,
      HotJoin,
      IBICheck,
      IBIRxData,
      IBIRxWait: bcl_tfr_ststat_o = BCLState_IBIRead;
      default:   bcl_tfr_ststat_o = start_request ? BCLState_StartHold : BCLState_Idle;
    endcase
  end

  assign cmd_tid_o = cmd_attrs.tid;   // Transaction ID.

  // Detection and reporting of CE[3:0] error conditions.
  assign ctrl_error_o = {1'b0,
                         // No ACK in response to I3C Broadcast Address (7'h7e).
                         &{state_q == WaitAckb, cmd_attrs.addr_bcst, trx_arb_i.nack},
                         1'b0,
                         1'b0};

  // Signals that the logic does not use (yet).
  // - FIFO resets other than those of the IBI queues are handled elsewhere.
  logic unused_fifo_rst;
  always_comb begin
    unused_fifo_rst = 1'b0;
    for (int unsigned f = 0; f < FIFO_Count; f++) begin
      if (!(f inside {FIFO_IBIQ, FIFO_IBIStD})) unused_fifo_rst ^= fifo_rst_i[f];
    end
  end
  // - fields of the HC_CONTROL register that other logic handles or that are not implemented.
  logic unused_hc_control;
  assign unused_hc_control = ^{hc_control_i.abort,
                               hc_control_i.bus_enable, hc_control_i.data_byte_order_mode,
                               hc_control_i.halt_on_cmd_seq_timeout,
                               hc_control_i.i2c_dev_present, hc_control_i.mode_selector,
                               hc_control_i.resume};
  // - buffer status and broadcast writes from the Standby Controller that are not used yet.
  logic unused_buf_status;
  assign unused_buf_status = ^{txbuf_rempty_i, rxbuf_wfull_i, ibi_data_wfull_i,
                               stby_bcst_wvalid_i, stby_bcst_wdata_i};
  // - transceiver response fields that are not used yet.
  logic unused_trx_rsp;
  assign unused_trx_rsp = ^{trx_rdata_i.rearly, trx_rdata_i.rerr, trx_rsp_i.wearly,
                            trx_rsp_i.werr, trx_rsp_i.wlen};
  // - reporting of data loss not yet implemented.
  logic unused_rxdata_loss;
  assign unused_rxdata_loss = ^{rxbuf_data_loss, ibi_data_loss};
  // - fields of the Command Descriptor interpretations that the logic does not need.
  logic unused_cmd_desc;
  assign unused_cmd_desc = ^{cmd_intn.cmd_attr, cmd_intn.mipi_reserved[31:19], cmd_intn.tid,
                             cmd_intn.vend_info_present, cmd_intn.vendor_specific, cmd_daa,
                             cmd_combo, cmd_reg.cmd, cmd_reg.cmd_attr, cmd_reg.cp, cmd_reg.dbp,
                             cmd_reg.def_byte, cmd_reg.dev_index, cmd_reg.mode, cmd_reg.reserved,
                             cmd_reg.reserved1, cmd_reg.rnw, cmd_reg.short_read_err, cmd_reg.tid,
                             cmd_reg.toc, cmd_reg.wroc, cmd_imm.cmd, cmd_imm.cmd_attr, cmd_imm.cp,
                             cmd_imm.dev_index, cmd_imm.mode, cmd_imm.reserved, cmd_imm.rnw,
                             cmd_imm.tid, cmd_imm.toc, cmd_imm.wroc};
  // - Controller Role Requests and DAT cache hits are not handled yet.
  logic unused_ibi_handling;
  assign unused_ibi_handling = ^{crr_reject, datc_hit};

endmodule
