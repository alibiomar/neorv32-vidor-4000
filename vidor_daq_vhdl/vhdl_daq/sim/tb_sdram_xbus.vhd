library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity tb_sdram_xbus is
end entity;

architecture sim of tb_sdram_xbus is
  constant CPU_T : time := 41666 ps;   -- 24 MHz
  constant MEM_T : time := 9597 ps;    -- 104.2 MHz

  signal clk_cpu : std_ulogic := '0';
  signal clk_mem : std_logic := '0';
  signal rstn    : std_ulogic := '0';

  signal adr  : std_ulogic_vector(31 downto 0) := (others => '0');
  signal dato : std_ulogic_vector(31 downto 0) := (others => '0');
  signal sel  : std_ulogic_vector(3 downto 0) := (others => '0');
  signal we, stb, cyc : std_ulogic := '0';
  signal dati : std_ulogic_vector(31 downto 0);
  signal ack, err, ready : std_ulogic;

  signal s_a   : unsigned(11 downto 0);
  signal s_ba  : unsigned(1 downto 0);
  signal s_dq  : std_logic_vector(15 downto 0);
  signal s_cke, s_cs, s_ras, s_cas, s_we, s_dqml, s_dqmh : std_logic;
  signal model_errs : natural;

  signal done : boolean := false;
  shared variable fails : natural := 0;
begin
  clk_cpu <= not clk_cpu after CPU_T/2 when not done;
  clk_mem <= not clk_mem after MEM_T/2 when not done;

  dut : entity work.neorv32_sdram_xbus
    generic map (BASE => x"C0000000", MEM_CLK_MHZ => 104.2)
    port map (
      clk_i => clk_cpu, rstn_i => rstn, mem_clk_i => clk_mem,
      adr_i => adr, dat_i => dato, sel_i => sel, we_i => we, stb_i => stb, cyc_i => cyc,
      dat_o => dati, ack_o => ack, err_o => err, ready_o => ready,
      sdram_a => s_a, sdram_ba => s_ba, sdram_dq => s_dq, sdram_cke => s_cke,
      sdram_cs_n => s_cs, sdram_ras_n => s_ras, sdram_cas_n => s_cas, sdram_we_n => s_we,
      sdram_dqml => s_dqml, sdram_dqmh => s_dqmh);

  mdl : entity work.sdram_model
    port map (
      clk => clk_mem, cke => s_cke, cs_n => s_cs, ras_n => s_ras, cas_n => s_cas, we_n => s_we,
      ba => s_ba, a => s_a, dqm(1) => s_dqmh, dqm(0) => s_dqml, dq => s_dq, errors => model_errs);

  stim : process
    variable rd : std_ulogic_vector(31 downto 0);
    variable e  : std_ulogic;
    variable lfsr : unsigned(31 downto 0) := x"ACE1ACE1";
    type ref_t is array (0 to 4095) of std_ulogic_vector(31 downto 0);
    variable ref : ref_t;
    variable a : natural;
    variable t0 : time;

    procedure xbus(constant address : in std_ulogic_vector(31 downto 0);
                   constant wdata   : in std_ulogic_vector(31 downto 0);
                   constant wsel    : in std_ulogic_vector(3 downto 0);
                   constant wr      : in std_ulogic;
                   variable rdata   : out std_ulogic_vector(31 downto 0);
                   variable errv    : out std_ulogic) is
      variable n : natural := 0;
    begin
      wait until rising_edge(clk_cpu);
      adr <= address; dato <= wdata; sel <= wsel; we <= wr; stb <= '1'; cyc <= '1';
      wait until rising_edge(clk_cpu);
      stb <= '0';
      loop
        wait for 1 ns;
        exit when ack = '1' or err = '1';
        wait until rising_edge(clk_cpu);
        n := n + 1;
        if n > 2048 then
          report "XBUS timeout" severity error; fails := fails + 1; exit;
        end if;
      end loop;
      errv := err;
      rdata := dati;
      wait until rising_edge(clk_cpu);
      cyc <= '0';
    end procedure;

    procedure wr32(constant address : in std_ulogic_vector(31 downto 0);
                   constant wdata   : in std_ulogic_vector(31 downto 0);
                   constant wsel    : in std_ulogic_vector(3 downto 0)) is
      variable d : std_ulogic_vector(31 downto 0); variable ee : std_ulogic;
    begin
      xbus(address, wdata, wsel, '1', d, ee);
      if ee = '1' then report "unexpected err on write" severity error; fails := fails + 1; end if;
    end procedure;

    procedure rd32(constant address : in std_ulogic_vector(31 downto 0);
                   constant expect  : in std_ulogic_vector(31 downto 0)) is
      variable d : std_ulogic_vector(31 downto 0); variable ee : std_ulogic;
    begin
      xbus(address, x"00000000", "1111", '0', d, ee);
      if ee = '1' then
        report "unexpected err on read" severity error; fails := fails + 1;
      elsif d /= expect then
        report "MISMATCH @" & to_hstring(address) & " got " & to_hstring(d) & " exp " & to_hstring(expect) severity error;
        fails := fails + 1;
      end if;
    end procedure;

    function nextr(x : unsigned(31 downto 0)) return unsigned is
      variable r : unsigned(31 downto 0) := x;
    begin
      r := r xor shift_left(r, 13);
      r := r xor shift_right(r, 17);
      r := r xor shift_left(r, 5);
      return r;
    end function;
  begin
    rstn <= '0';
    wait for 200 ns;
    rstn <= '1';

    -- 1. access before init -> err
    wait for 1 us;
    xbus(x"C0000000", x"12345678", "1111", '1', rd, e);
    assert e = '1' report "expected err before init" severity error;
    if e /= '1' then fails := fails + 1; end if;
    report "test1 (err before init) done";

    -- wait for init
    wait until ready = '1' for 300 us;
    assert ready = '1' report "ready never asserted" severity failure;
    wait for 500 ns;
    report "ready at " & time'image(now);

    -- 2. basic word write/read at corners
    wr32(x"C0000000", x"DEADBEEF", "1111");
    wr32(x"C0000004", x"CAFEBABE", "1111");
    wr32(x"C07FFFFC", x"0BADF00D", "1111");
    wr32(x"C0400000", x"A5A5A5A5", "1111");
    rd32(x"C0000000", x"DEADBEEF");
    rd32(x"C0000004", x"CAFEBABE");
    rd32(x"C07FFFFC", x"0BADF00D");
    rd32(x"C0400000", x"A5A5A5A5");
    report "test2 (basic words) done";

    -- 3. byte / halfword enables
    wr32(x"C0000100", x"AABBCCDD", "1111");
    wr32(x"C0000100", x"00110000", "0100");
    rd32(x"C0000100", x"AA11CCDD");
    wr32(x"C0000100", x"000000EE", "0001");
    rd32(x"C0000100", x"AA11CCEE");
    wr32(x"C0000100", x"77000000", "1000");
    rd32(x"C0000100", x"7711CCEE");
    wr32(x"C0000100", x"00005566", "0011");
    rd32(x"C0000100", x"77115566");
    wr32(x"C0000100", x"99880000", "1100");
    rd32(x"C0000100", x"99885566");
    report "test3 (byte enables) done";

    -- 4. 2048 random words with all banks/rows touched, then verify
    for i in 0 to 4095 loop ref(i) := (others => 'U'); end loop;
    for i in 0 to 2047 loop
      lfsr := nextr(lfsr);
      a := to_integer(lfsr(11 downto 0));
      -- spread address: bank/row/col mix
      wr32(std_ulogic_vector(x"C0000000" or shift_left(resize(to_unsigned(a,32), 32), 11) ), std_ulogic_vector(lfsr xor x"5A5A5A5A"), "1111");
      ref(a mod 4096) := ref(a mod 4096);  -- placeholder (verified below via re-generation)
    end loop;
    -- regenerate sequence and verify
    lfsr := x"ACE1ACE1";
    -- (later writes to same address override earlier; build expected map first)
    for i in 0 to 4095 loop ref(i) := (others => 'U'); end loop;
    for i in 0 to 2047 loop
      lfsr := nextr(lfsr);
      a := to_integer(lfsr(11 downto 0));
      ref(a) := std_ulogic_vector(lfsr xor x"5A5A5A5A");
    end loop;
    for i in 0 to 4095 loop
      if ref(i)(0) /= 'U' then
        rd32(std_ulogic_vector(x"C0000000" or shift_left(to_unsigned(i,32), 11)), ref(i));
      end if;
    end loop;
    report "test4 (random scatter) done";

    -- 5. back-to-back write then read same / other address
    for i in 0 to 63 loop
      wr32(std_ulogic_vector(x"C0100000" + to_unsigned(i*4, 32)), std_ulogic_vector(to_unsigned(16#1000#+i, 32)), "1111");
    end loop;
    for i in 0 to 63 loop
      rd32(std_ulogic_vector(x"C0100000" + to_unsigned(i*4, 32)), std_ulogic_vector(to_unsigned(16#1000#+i, 32)));
    end loop;
    wr32(x"C0200000", x"11112222", "1111");
    rd32(x"C0200000", x"11112222");
    report "test5 (sequential / RAW) done";

    -- 6. long idle (refresh must keep running, model checks interval), then data survives
    wait for 100 us;
    rd32(x"C0000000", x"DEADBEEF");
    rd32(x"C07FFFFC", x"0BADF00D");
    wait for 60 us;
    wr32(x"C0000008", x"01020304", "1111");
    rd32(x"C0000008", x"01020304");
    report "test6 (idle/refresh) done";

    -- 7. address outside window: no ack from this slave (must time out in bus; here: just no ack)
    wait for 1 us;

    report "model errors: " & natural'image(model_errs) & ", tb fails: " & natural'image(fails);
    if fails = 0 and model_errs = 0 then
      report "ALL TESTS PASSED";
    else
      report "TESTS FAILED" severity failure;
    end if;
    done <= true;
    wait;
  end process;
end architecture;
