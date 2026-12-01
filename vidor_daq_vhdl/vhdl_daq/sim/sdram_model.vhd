-- Behavioral SDR SDRAM model, 4M x 16 (12 row / 8 col / 4 bank... 2 bank bits), CL2, BL2, sequential.
-- Checks: init sequence, mode register, tRCD, tRC, tRP (after auto-precharge), refresh interval, row state.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity sdram_model is
  generic (
    T_RCD : time := 18 ns;
    T_RC  : time := 60 ns;
    T_RP  : time := 18 ns;
    T_WR  : time := 12 ns;
    T_REF_MAX : time := 15600 ns
  );
  port (
    clk   : in    std_logic;
    cke   : in    std_logic;
    cs_n  : in    std_logic;
    ras_n : in    std_logic;
    cas_n : in    std_logic;
    we_n  : in    std_logic;
    ba    : in    unsigned(1 downto 0);
    a     : in    unsigned(11 downto 0);
    dqm   : in    std_logic_vector(1 downto 0);
    dq    : inout std_logic_vector(15 downto 0);
    errors : out  natural
  );
end entity;

architecture sim of sdram_model is
  type mem_t is array (0 to 2**22-1) of integer range -1 to 65535;
  type time_arr is array (0 to 3) of time;
  type row_arr is array (0 to 3) of integer;
begin
  process (clk)
    variable mem        : mem_t := (others => -1);
    variable open_row   : row_arr := (others => -1);
    variable t_act      : time_arr := (others => -1 ms);
    variable t_ready    : time_arr := (others => -1 ms);   -- earliest next ACTIVE (after auto precharge)
    variable cmd        : std_logic_vector(2 downto 0);
    variable mode_set   : boolean := false;
    variable n_ref_init : natural := 0;
    variable pre_done   : boolean := false;
    variable t_lastref  : time := -1 ms;
    variable refs_seen  : boolean := false;
    variable cl         : integer := 0;
    variable bl         : integer := 0;
    variable errs       : natural := 0;
    -- read pipeline
    variable rd_active  : boolean := false;
    variable rd_cnt     : integer := 0;
    variable rd_idx     : integer := 0;
    -- write second beat
    variable wr_pend    : boolean := false;
    variable wr_idx     : integer := 0;
    variable wr_ap_t    : time;
    variable idx        : integer;
    variable w          : integer;
    variable cur        : std_logic_vector(15 downto 0);

    procedure err(msg : string) is
    begin
      errs := errs + 1;
      report "SDRAM MODEL: " & msg severity error;
    end procedure;

    function index(b : unsigned(1 downto 0); r : integer; c : integer) return integer is
    begin
      return to_integer(b) * 2**20 + r * 256 + c;
    end function;
  begin
    if now = 0 ns then
      dq <= (others => 'Z');   -- initialise driver (otherwise 'U' pollutes the bus)
      errors <= 0;
    end if;
    if rising_edge(clk) then
      errors <= errs;

      -- ongoing read burst output
      if rd_active then
        rd_cnt := rd_cnt + 1;
        if rd_cnt = cl - 1 then
          w := mem(rd_idx);
          if w < 0 then dq <= (others => 'X') after 1 ns; else dq <= std_logic_vector(to_unsigned(w,16)) after 1 ns; end if;
        elsif rd_cnt = cl then
          w := mem(rd_idx + 1);
          if w < 0 then dq <= (others => 'X') after 1 ns; else dq <= std_logic_vector(to_unsigned(w,16)) after 1 ns; end if;
        elsif rd_cnt = cl + 1 then
          dq <= (others => 'Z') after 1 ns;
          rd_active := false;
        end if;
      end if;

      -- second write beat
      if wr_pend then
        for i in 0 to 1 loop null; end loop;
        w := mem(wr_idx + 1);
        cur := dq;
        if w < 0 then w := 0; end if;
        if dqm(0) = '0' then w := (w / 256) * 256 + to_integer(unsigned(cur(7 downto 0))); end if;
        if dqm(1) = '0' then w := (w mod 256) + to_integer(unsigned(cur(15 downto 8))) * 256; end if;
        mem(wr_idx + 1) := w;
        wr_pend := false;
        wr_ap_t := now;
      end if;

      if cke = '1' and cs_n = '0' then
        cmd := ras_n & cas_n & we_n;
        case cmd is
          when "000" =>   -- LOAD MODE
            if not pre_done or n_ref_init < 2 then err("LOAD MODE before precharge + 2 refresh"); end if;
            cl := to_integer(a(6 downto 4));
            bl := 2 ** to_integer(a(2 downto 0));
            if a(9) /= '0' then err("write burst mode not burst (A9)"); end if;
            if a(3) /= '0' then err("burst type not sequential"); end if;
            if cl /= 2 or bl /= 2 then err("unexpected CL/BL"); end if;
            mode_set := true;

          when "001" =>   -- AUTO REFRESH
            if not mode_set then
              n_ref_init := n_ref_init + 1;
            else
              if t_lastref >= 0 ns and (now - t_lastref) > T_REF_MAX then err("refresh interval exceeded"); end if;
              t_lastref := now;
              refs_seen := true;
              for b in 0 to 3 loop
                if open_row(b) >= 0 then err("AUTO REFRESH with open row"); end if;
              end loop;
            end if;

          when "010" =>   -- PRECHARGE
            if a(10) = '1' then
              pre_done := true;
              for b in 0 to 3 loop open_row(b) := -1; end loop;
            end if;

          when "011" =>   -- ACTIVE
            if not mode_set then err("ACTIVE before mode register set"); end if;
            if open_row(to_integer(ba)) >= 0 then err("ACTIVE on open bank"); end if;
            if t_act(to_integer(ba)) >= 0 ns and (now - t_act(to_integer(ba))) < T_RC then err("tRC violation"); end if;
            if t_ready(to_integer(ba)) >= 0 ns and now < t_ready(to_integer(ba)) then err("tRP/tWR violation after auto-precharge"); end if;
            open_row(to_integer(ba)) := to_integer(a);
            t_act(to_integer(ba)) := now;

          when "101" =>   -- READ
            if open_row(to_integer(ba)) < 0 then err("READ on closed bank"); end if;
            if (now - t_act(to_integer(ba))) < T_RCD then err("tRCD violation (read)"); end if;
            rd_idx := index(ba, open_row(to_integer(ba)), to_integer(a(7 downto 0)));
            rd_active := true; rd_cnt := 0;
            if a(10) = '1' then
              t_ready(to_integer(ba)) := now + T_RP;   -- coarse
              open_row(to_integer(ba)) := -1;
            end if;

          when "100" =>   -- WRITE
            if open_row(to_integer(ba)) < 0 then err("WRITE on closed bank"); end if;
            if (now - t_act(to_integer(ba))) < T_RCD then err("tRCD violation (write)"); end if;
            idx := index(ba, open_row(to_integer(ba)), to_integer(a(7 downto 0)));
            w := mem(idx);
            cur := dq;
            if w < 0 then w := 0; end if;
            if dqm(0) = '0' then w := (w / 256) * 256 + to_integer(unsigned(cur(7 downto 0))); end if;
            if dqm(1) = '0' then w := (w mod 256) + to_integer(unsigned(cur(15 downto 8))) * 256; end if;
            mem(idx) := w;
            wr_idx := idx; wr_pend := true;
            if a(10) = '1' then
              t_ready(to_integer(ba)) := now + 2 * 9600 ps + T_WR + T_RP;  -- last data one clk later
              open_row(to_integer(ba)) := -1;
            end if;

          when others => null;
        end case;
      end if;
    end if;
  end process;
end architecture;
