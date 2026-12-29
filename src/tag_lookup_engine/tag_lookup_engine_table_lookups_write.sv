module tag_lookup_engine_table_lookups_write #(
  parameter type tag_req_t = logic,
  parameter type leaf_data_req_t = logic,
  parameter type root_data_req_t = logic,
  parameter type root_read_resp_t = logic,
  parameter type tag_write_resp_t = logic,
  parameter type axi_addr_t = logic,
  parameter type axi_slv_id_t = logic,
  parameter int unsigned GROUPING_FACTOR = 256,
  parameter int unsigned BITS_PER_ROOT_FLIT = 4,
  parameter int unsigned BITS_PER_LEAF_FLIT = 4,
  parameter int unsigned MAX_IN_FLIGHT = 4
) (
  input  logic            clk_i,
  input  logic            rst_ni,
  // incoming interface
  input  logic            req_valid_i,
  output logic            req_ready_o,
  input  tag_req_t        req_i,
  input  logic            data_valid_i,
  output logic            data_ready_o,
  input  leaf_data_req_t  data_i,
  output logic            resp_valid_o,
  input  logic            resp_ready_i,
  output tag_write_resp_t resp_o,
  // outgoing root read interface
  output logic            root_rd_req_valid_o,
  input  logic            root_rd_req_ready_i,
  output tag_req_t        root_rd_req_o,
  input  logic            root_rd_resp_valid_i,
  output logic            root_rd_resp_ready_o,
  input  root_read_resp_t root_rd_resp_i,
  // outgoing root write interface
  output logic            root_req_valid_o,
  input  logic            root_req_ready_i,
  output tag_req_t        root_req_o,
  output logic            root_data_valid_o,
  input  logic            root_data_ready_i,
  output root_data_req_t  root_data_o,
  input  logic            root_resp_valid_i,
  output logic            root_resp_ready_o,
  input  tag_write_resp_t root_resp_i,
  // outgoing leaf interface
  output logic            leaf_req_valid_o,
  input  logic            leaf_req_ready_i,
  output tag_req_t        leaf_req_o,
  output logic            leaf_data_valid_o,
  input  logic            leaf_data_ready_i,
  output leaf_data_req_t  leaf_data_o,
  input  logic            leaf_resp_valid_i,
  output logic            leaf_resp_ready_o,
  input  tag_write_resp_t leaf_resp_i,
  // performance events
  output axi_tagctrl_pkg::tag_lookup_engine_table_lookups_write_events_t events_o
);

  localparam int unsigned SB_IDX_W = $clog2(MAX_IN_FLIGHT);
  localparam int unsigned ROOT_IDX_SHIFT = $clog2(GROUPING_FACTOR);
  localparam int unsigned LEAF_FLIT_SHIFT = $clog2(BITS_PER_LEAF_FLIT);
  localparam int unsigned ROOT_DATA_W = $bits(root_data_o.data);
  localparam int unsigned ROOT_BIT_IDX_W = (ROOT_DATA_W > 1) ? $clog2(ROOT_DATA_W) : 1;
  localparam int unsigned LEAF_FLITS = (GROUPING_FACTOR + BITS_PER_LEAF_FLIT - 1) / BITS_PER_LEAF_FLIT;
  localparam int unsigned FLIT_CNT_W = (LEAF_FLITS > 1) ? $clog2(LEAF_FLITS) : 1;

  function automatic tag_req_t lookup_req(logic [SB_IDX_W-1:0] slot, axi_addr_t addr);
    tag_req_t req = '0;
    req.a_x_id[SB_IDX_W-1:0] = slot;
    req.a_x_addr = addr;
    req.x_last = 1'b1;
    return req;
  endfunction

  // Scoreboard tracking structure
  typedef struct packed {
    logic allocated;
    logic last_of_req;
    logic write_is_nonzero;
    logic root_is_one;
    logic root_rd_sent;
    logic root_rd_received;
    logic root_wr_sent;
    logic root_wr_data_sent;
    logic root_wr_received;
    logic leaf_wr_sent;
    logic leaf_wr_data_sent;
    logic leaf_wr_synth_zero_line;
    logic [FLIT_CNT_W-1:0] leaf_wr_req_flit_cnt;
    logic [FLIT_CNT_W-1:0] leaf_wr_data_flit_cnt;
    logic [FLIT_CNT_W-1:0] leaf_wr_resp_cnt;
    logic leaf_wr_received;
    tag_write_resp_t leaf_wr_resp;
    // Sticky error from the root read, root write, or any leaf write.
    logic err;
    axi_addr_t addr;
    axi_slv_id_t og_id;
    leaf_data_req_t data;
  } sb_entry_t;

  sb_entry_t [MAX_IN_FLIGHT-1:0] sb_d, sb_q;
  logic [SB_IDX_W-1:0] alloc_ptr_d, alloc_ptr_q;
  logic [SB_IDX_W-1:0] retire_ptr_d, retire_ptr_q;
  axi_pkg::len_t alloc_cnt_d, alloc_cnt_q; // entries allocated to current request
  axi_pkg::resp_t err_resp_d, err_resp_q; // track error responses

  always_ff @(posedge clk_i or negedge rst_ni) begin
    if (!rst_ni) begin
      sb_q <= '0;
      alloc_ptr_q <= '0;
      retire_ptr_q <= '0;
      alloc_cnt_q <= '0;
      err_resp_q <= axi_pkg::RESP_OKAY;
    end else begin
      sb_q <= sb_d;
      alloc_ptr_q <= alloc_ptr_d;
      retire_ptr_q <= retire_ptr_d;
      alloc_cnt_q <= alloc_cnt_d;
      err_resp_q <= err_resp_d;
    end
  end

  typedef logic [MAX_IN_FLIGHT-1:0] dependency_mask_t;
  dependency_mask_t root_unsettled, root_blocked, incoming_dependencies;
  dependency_mask_t root_dependencies_q [MAX_IN_FLIGHT];

  // Record dependencies on the physical slots of older writes. A root bit
  // settles once its read confirms the value or its required set is acknowledged.
  // Clearing references as soon as a slot settles also prevents a later reuse
  // of that slot from creating a dependency on a younger entry.
  for (genvar i = 0; i < MAX_IN_FLIGHT; i++) begin : gen_root_dependencies
    assign root_unsettled[i] = sb_q[i].allocated &&
        !(sb_q[i].root_rd_received && (sb_q[i].root_is_one ||
           !sb_q[i].write_is_nonzero || sb_q[i].root_wr_received));
    assign root_blocked[i] = |(root_dependencies_q[i] & root_unsettled);
    always_ff @(posedge clk_i or negedge rst_ni) begin
      if (!rst_ni) root_dependencies_q[i] <= '0;
      else if (accept_req && alloc_ptr_q == SB_IDX_W'(i))
        root_dependencies_q[i] <= incoming_dependencies;
      else root_dependencies_q[i] <= root_dependencies_q[i] & root_unsettled;
    end
  end

  logic accept_req;
  logic last_entry;
  axi_addr_t entry_addr;
  logic [SB_IDX_W-1:0] root_rd_slot, root_wr_slot, leaf_wr_slot;
  logic root_wr_selected, leaf_wr_selected;
  sb_entry_t curr_sb;
  logic root_rd_done;
  logic root_wr_done;
  logic leaf_wr_done;

  always_comb begin

    // local helper variables
    automatic sb_entry_t sb_alloc;
    automatic sb_entry_t [MAX_IN_FLIGHT-1:0] sb_r = sb_q;

    automatic logic [MAX_IN_FLIGHT-1:0] leaf_wr_synth_zero_line;
    automatic logic [MAX_IN_FLIGHT-1:0] root_rd_received;
    automatic logic [MAX_IN_FLIGHT-1:0] root_is_one;

    // default assignements
    alloc_ptr_d = alloc_ptr_q;
    retire_ptr_d = retire_ptr_q;
    alloc_cnt_d = alloc_cnt_q;
    err_resp_d = err_resp_q;

    // first entry looks up requested address, following ones start of each next flit
    last_entry = alloc_cnt_q == req_i.extra_flits;
    entry_addr = req_i.a_x_addr;
    if (alloc_cnt_q != 0) begin
      entry_addr = ((req_i.a_x_addr >> LEAF_FLIT_SHIFT) + axi_addr_t'(alloc_cnt_q))
                   << LEAF_FLIT_SHIFT;
    end

    // Every occupied slot is older than the new allocation. Compare its
    // 12-bit root key once here instead of comparing every pair during issue.
    // A key alias can delay an unrelated write, while the same root bit always matches.
    for (int unsigned i = 0; i < MAX_IN_FLIGHT; i++) begin
      incoming_dependencies[i] = root_unsettled[i] &&
          12'(sb_q[i].addr >> ROOT_IDX_SHIFT) == 12'(entry_addr >> ROOT_IDX_SHIFT);
    end

    accept_req = !sb_q[alloc_ptr_q].allocated && req_valid_i && data_valid_i;
    req_ready_o = accept_req && last_entry;
    data_ready_o = accept_req;
    if (accept_req) begin
      sb_alloc.allocated = 1'b1;
      sb_alloc.last_of_req = last_entry;
      sb_alloc.write_is_nonzero = |(data_i.bit_en & data_i.data);
      sb_alloc.root_is_one = 1'b0;
      sb_alloc.root_rd_sent = 1'b0;
      sb_alloc.root_rd_received = 1'b0;
      sb_alloc.root_wr_sent = 1'b0;
      sb_alloc.root_wr_data_sent = 1'b0;
      sb_alloc.root_wr_received = 1'b0;
      sb_alloc.leaf_wr_sent = 1'b0;
      sb_alloc.leaf_wr_data_sent = 1'b0;
      sb_alloc.leaf_wr_synth_zero_line = 1'b0;
      sb_alloc.leaf_wr_req_flit_cnt = '0;
      sb_alloc.leaf_wr_data_flit_cnt = '0;
      sb_alloc.leaf_wr_resp_cnt = '0;
      sb_alloc.leaf_wr_received = 1'b0;
      sb_alloc.leaf_wr_resp = '0;
      sb_alloc.err = 1'b0;
      sb_alloc.addr = entry_addr;
      sb_alloc.og_id = req_i.a_x_id;
      sb_alloc.data = data_i;
      alloc_ptr_d = alloc_ptr_q + 1;
      alloc_cnt_d = last_entry ? '0 : alloc_cnt_q + 1;
      sb_r[alloc_ptr_q] = sb_alloc;
    end
    sb_d = sb_r;
    events_o.alloc = accept_req;
    events_o.alloc_tags_zero = accept_req && !sb_alloc.write_is_nonzero;

    // initialize bypass signals
    for (int unsigned i = 0; i < MAX_IN_FLIGHT; i++) begin
      leaf_wr_synth_zero_line[i] = sb_r[i].leaf_wr_synth_zero_line;
      root_rd_received[i] = sb_r[i].root_rd_received;
      root_is_one[i] = sb_r[i].root_is_one;
    end

    // root reads //
    ////////////////
    // Issue the oldest ready root read. An early read of an unsettled zero
    // could trigger a leaf zero-fill and erase an older entry's tags.
    root_rd_req_valid_o = 1'b0;
    root_rd_slot = '0;
    for (int unsigned i = 0; i < MAX_IN_FLIGHT; i++) begin
      automatic logic [SB_IDX_W-1:0] idx = retire_ptr_q + i;
      automatic logic blocked =
          (accept_req && idx == alloc_ptr_q) ? (|incoming_dependencies) : root_blocked[idx];
      if (sb_r[idx].allocated && !sb_r[idx].root_rd_sent && !blocked) begin
        root_rd_req_valid_o = 1'b1;
        root_rd_slot = idx;
        break;
      end
    end
    root_rd_req_o = '0;
    if (root_rd_req_valid_o) begin
      root_rd_req_o = lookup_req(root_rd_slot, sb_r[root_rd_slot].addr >> ROOT_IDX_SHIFT);
      if (root_rd_req_ready_i) sb_d[root_rd_slot].root_rd_sent = 1'b1;
    end
    // collect root read responses
    root_rd_resp_ready_o = 1'b1;
    if (root_rd_resp_valid_i) begin
      automatic logic [SB_IDX_W-1:0] resp_idx = root_rd_resp_i.id[SB_IDX_W-1:0];
      automatic logic [ROOT_BIT_IDX_W-1:0] bit_idx = ROOT_BIT_IDX_W'(sb_r[resp_idx].addr >> ROOT_IDX_SHIFT);
      root_rd_received[resp_idx] = 1'b1;
      sb_d[resp_idx].root_rd_received = root_rd_received[resp_idx];

      root_is_one[resp_idx] = root_rd_resp_i.data[bit_idx];
      // On an error (e.g. an uncorrectable ECC error in the root cache), whether the leaf exists
      // is unknown: never leave a stale tag set. A write that clears tags assumes that the leaf
      // exists and clears them in the leaf (if the leaf does not exist, its line is zeroed when
      // the leaf is created). A write that sets a tag assumes that the leaf does not exist and
      // writes a zeroed leaf line (which may only clear tags of the other capabilities of the
      // line). The error is reported in the write response.
      if (root_rd_resp_i.resp != axi_pkg::RESP_OKAY) begin
        root_is_one[resp_idx] = !sb_r[resp_idx].write_is_nonzero;
        sb_d[resp_idx].err = 1'b1;
      end
      sb_d[resp_idx].root_is_one = root_is_one[resp_idx];
      // set the flit count for leaf writes
      // detect if synthesizing a line of zeroes is necessary
      sb_d[resp_idx].leaf_wr_req_flit_cnt = '0;
      sb_d[resp_idx].leaf_wr_data_flit_cnt = '0;
      sb_d[resp_idx].leaf_wr_resp_cnt = '0;
      if (!root_is_one[resp_idx] && sb_r[resp_idx].write_is_nonzero) begin
        leaf_wr_synth_zero_line[resp_idx] = 1'b1;
      end else begin // otherwise a single flit is needed
        leaf_wr_synth_zero_line[resp_idx] = 1'b0;
      end
      sb_d[resp_idx].leaf_wr_synth_zero_line = leaf_wr_synth_zero_line[resp_idx];
    end

    // root writes //
    /////////////////
    // Choose the oldest root write still sending either channel. Decode the
    // selected bit once, after arbitration, and use it for both data and mask.
    root_wr_selected = 1'b0;
    root_wr_slot = '0;
    for (int unsigned i = 0; i < MAX_IN_FLIGHT; i++) begin
      automatic logic [SB_IDX_W-1:0] idx = retire_ptr_q + i;
      if (sb_r[idx].allocated && sb_r[idx].root_rd_received &&
          sb_r[idx].write_is_nonzero && !sb_r[idx].root_is_one &&
          (!sb_r[idx].root_wr_sent || !sb_r[idx].root_wr_data_sent)) begin
        root_wr_selected = 1'b1;
        root_wr_slot = idx;
        break;
      end
    end
    root_req_valid_o = 1'b0;
    root_req_o = '0;
    root_data_valid_o = 1'b0;
    root_data_o = '0;
    if (root_wr_selected) begin
      automatic sb_entry_t entry = sb_r[root_wr_slot];
      automatic axi_addr_t root_addr = entry.addr >> ROOT_IDX_SHIFT;
      automatic logic [ROOT_BIT_IDX_W-1:0] bit_idx = ROOT_BIT_IDX_W'(root_addr);
      if (!entry.root_wr_sent) begin
        root_req_valid_o = 1'b1;
        root_req_o = lookup_req(root_wr_slot, root_addr);
        if (root_req_ready_i) sb_d[root_wr_slot].root_wr_sent = 1'b1;
      end
      if (!entry.root_wr_data_sent) begin
        root_data_valid_o = 1'b1;
        root_data_o.data = ROOT_DATA_W'(1) << bit_idx;
        root_data_o.bit_en = root_data_o.data;
        if (root_data_ready_i) sb_d[root_wr_slot].root_wr_data_sent = 1'b1;
      end
    end
    // collect root write responses
    root_resp_ready_o = 1'b1;
    if (root_resp_valid_i) begin
      automatic logic [SB_IDX_W-1:0] resp_idx = root_resp_i.id[SB_IDX_W-1:0];
      sb_d[resp_idx].root_wr_received = 1'b1;
      if (root_resp_i.resp != axi_pkg::RESP_OKAY) sb_d[resp_idx].err = 1'b1;
    end

    // Keep selecting the oldest entry that needs leaf writes until it retires,
    // including while awaiting its acknowledgments. A younger write cannot put
    // tags into a line behind an older write that might still be zero-filling it.
    leaf_wr_selected = 1'b0;
    leaf_wr_slot = '0;
    for (int unsigned i = 0; i < MAX_IN_FLIGHT; i++) begin
      automatic logic [SB_IDX_W-1:0] idx = retire_ptr_q + i;
      if (sb_r[idx].allocated && sb_r[idx].root_rd_received &&
          (sb_r[idx].write_is_nonzero || sb_r[idx].root_is_one)) begin
        leaf_wr_selected = 1'b1;
        leaf_wr_slot = idx;
        break;
      end
    end

    // Generate the address and data only for the selected slot. The request
    // and data channels advance independently during a synthesized zero line.
    leaf_req_valid_o = 1'b0;
    leaf_req_o = '0;
    leaf_data_valid_o = 1'b0;
    leaf_data_o = '0;
    if (leaf_wr_selected) begin
      automatic sb_entry_t entry = sb_r[leaf_wr_slot];
      automatic axi_addr_t line_addr = (entry.addr >> ROOT_IDX_SHIFT) << ROOT_IDX_SHIFT;
      automatic logic [FLIT_CNT_W-1:0] target_flit =
          (LEAF_FLITS > 1) ? entry.addr[LEAF_FLIT_SHIFT +: FLIT_CNT_W] : '0;
      if (!entry.leaf_wr_sent) begin
        leaf_req_valid_o = 1'b1;
        leaf_req_o = lookup_req(leaf_wr_slot, entry.leaf_wr_synth_zero_line ?
            line_addr + (axi_addr_t'(entry.leaf_wr_req_flit_cnt) << LEAF_FLIT_SHIFT) :
            entry.addr);
        if (leaf_req_ready_i) begin
          sb_d[leaf_wr_slot].leaf_wr_req_flit_cnt = entry.leaf_wr_req_flit_cnt + 1;
          if (!entry.leaf_wr_synth_zero_line || entry.leaf_wr_req_flit_cnt == LEAF_FLITS - 1)
            sb_d[leaf_wr_slot].leaf_wr_sent = 1'b1;
        end
      end
      if (!entry.leaf_wr_data_sent) begin
        leaf_data_valid_o = 1'b1;
        leaf_data_o = entry.data;
        if (entry.leaf_wr_synth_zero_line) begin
          leaf_data_o.data = (entry.leaf_wr_data_flit_cnt == target_flit) ?
                            (entry.data.data & entry.data.bit_en) : '0;
          leaf_data_o.bit_en = '1;
        end
        if (leaf_data_ready_i) begin
          sb_d[leaf_wr_slot].leaf_wr_data_flit_cnt = entry.leaf_wr_data_flit_cnt + 1;
          if (!entry.leaf_wr_synth_zero_line || entry.leaf_wr_data_flit_cnt == LEAF_FLITS - 1)
            sb_d[leaf_wr_slot].leaf_wr_data_sent = 1'b1;
        end
      end
    end
    // collect leaf write responses
    leaf_resp_ready_o = 1'b1;
    if (leaf_resp_valid_i) begin
      automatic logic [SB_IDX_W-1:0] resp_idx = leaf_resp_i.id[SB_IDX_W-1:0];
      sb_d[resp_idx].leaf_wr_resp = leaf_resp_i;
      if (leaf_resp_i.resp != axi_pkg::RESP_OKAY) sb_d[resp_idx].err = 1'b1;
      sb_d[resp_idx].leaf_wr_resp_cnt = sb_r[resp_idx].leaf_wr_resp_cnt + 1;
      if (sb_q[resp_idx].leaf_wr_resp_cnt == (sb_r[resp_idx].leaf_wr_synth_zero_line ? LEAF_FLITS - 1 : 0)) begin
        sb_d[resp_idx].leaf_wr_received = 1'b1;
      end
    end

    // retire //
    ////////////
    resp_valid_o = 1'b0;
    resp_o = '0;

    curr_sb = sb_r[retire_ptr_q];
    root_rd_done = curr_sb.write_is_nonzero || curr_sb.root_rd_received;
    root_wr_done = !(curr_sb.write_is_nonzero && !curr_sb.root_is_one) || curr_sb.root_wr_received;
    leaf_wr_done = !(curr_sb.write_is_nonzero ||  curr_sb.root_is_one) || curr_sb.leaf_wr_received;

    events_o.retire_wait = 1'b0;
    events_o.retire_wait_root = 1'b0;
    events_o.retire_wait_leaf = 1'b0;
    events_o.retire_root_zero = 1'b0;
    if (curr_sb.allocated) begin
      if (root_rd_done && root_wr_done && leaf_wr_done) begin
        resp_valid_o = curr_sb.last_of_req; // only last response triggers overall response
        resp_o = curr_sb.leaf_wr_resp;
        resp_o.id = curr_sb.og_id;
        if (curr_sb.err && resp_o.resp == axi_pkg::RESP_OKAY) resp_o.resp = axi_pkg::RESP_SLVERR;
        if (err_resp_q != axi_pkg::RESP_OKAY) resp_o.resp = err_resp_q;

        if (resp_ready_i || !curr_sb.last_of_req) begin
          sb_d[retire_ptr_q].allocated = 1'b0;
          retire_ptr_d = retire_ptr_q + 1;
          events_o.retire_root_zero = !curr_sb.root_is_one;
          if (curr_sb.last_of_req) err_resp_d = axi_pkg::RESP_OKAY;
          else err_resp_d = resp_o.resp;
        end
      end else begin
        events_o.retire_wait = 1'b1;
        events_o.retire_wait_root = !root_rd_done || !root_wr_done;
        events_o.retire_wait_leaf = !leaf_wr_done;
      end
    end
  end

  // pragma translate_off
  initial begin : proc_assert_params
    assert_max_in_flight_pow2 :
    assert (MAX_IN_FLIGHT >= 2 && 2 ** SB_IDX_W == MAX_IN_FLIGHT)
    else $fatal(1, "Parameter `MAX_IN_FLIGHT` has to be a power of two >= 2!");
    assert_sb_idx_fits_id :
    assert (SB_IDX_W <= $bits(req_i.a_x_id))
    else $fatal(1, "Scoreboard index does not fit in the tag request ID field!");
    assert_leaf_flit_pow2 :
    assert (2 ** LEAF_FLIT_SHIFT == BITS_PER_LEAF_FLIT)
    else $fatal(1, "Parameter `BITS_PER_LEAF_FLIT` has to be a power of two!");
  end

  // Check the recorded dependencies against the direct age/key rule at issue.
  always_ff @(posedge clk_i) begin : proc_assert_root_rd_order
    if (rst_ni && root_rd_req_valid_o) begin
      automatic logic [SB_IDX_W-1:0] idx = root_rd_req_o.a_x_id[SB_IDX_W-1:0];
      automatic logic [SB_IDX_W-1:0] age = idx - retire_ptr_q;
      for (int unsigned i = 0; i < MAX_IN_FLIGHT; i++) begin
        automatic logic [SB_IDX_W-1:0] older = retire_ptr_q + i;
        if (i < age) begin
          assert_root_rd_order :
          assert (!(root_unsettled[older] &&
              12'(sb_q[older].addr >> ROOT_IDX_SHIFT) == 12'(root_rd_req_o.a_x_addr)))
          else $error("Root read of slot %0d overtakes unsettled slot %0d", idx, older);
        end
      end
    end
  end

  // A leaf write must not go out while an older entry under the same root bit still has leaf
  // writes to do or to have acknowledged: it would land before (or be erased by) the older
  // entry's flit or zero line. The oldest-first leaf selector enforces this.
  always_ff @(posedge clk_i) begin : proc_assert_leaf_wr_order
    if (rst_ni && leaf_req_valid_o && leaf_req_ready_i) begin
      automatic logic [SB_IDX_W-1:0] idx = leaf_req_o.a_x_id[SB_IDX_W-1:0];
      automatic logic [SB_IDX_W-1:0] age = idx - retire_ptr_q;
      for (int unsigned j = 0; j < MAX_IN_FLIGHT; j++) begin
        automatic logic [SB_IDX_W-1:0] older = retire_ptr_q + j;
        if (j < age) begin
          assert_leaf_wr_order :
          assert (!(sb_q[older].allocated && (sb_q[older].addr >> ROOT_IDX_SHIFT) == (sb_q[idx].addr >> ROOT_IDX_SHIFT)
                    && (sb_q[older].write_is_nonzero || sb_q[older].root_is_one)
                    && !sb_q[older].leaf_wr_received))
          else $error("Leaf write of entry %0d overtakes older entry %0d under the same root bit",
                      idx, older);
        end
      end
    end
  end
  // pragma translate_on

endmodule
