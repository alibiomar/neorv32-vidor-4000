-- ================================================================================ --
-- NEORV32 XBUS slave: 8 MB SDRAM window (MKR Vidor 4000, 4M x 16)                  --
-- Window: 0xC0000000 .. 0xC07FFFFF (BASE(31:23) decode). Byte/half/word access.    --
-- clk_i (CPU) and mem_clk_i (SDRAM controller) are treated as asynchronous:        --
-- toggle handshake + 2-FF synchronizers.                                           --
-- Access before SDRAM init is done -> err_o (init takes ~200 us after reset).      --
-- Writes are acked when the controller accepts them (posted write).                --
-- ================================================================================ --
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;
use ieee.math_real.all;

entity neorv32_sdram_xbus is
  generic (
    BASE        : std_ulogic_vector(31 downto 0) := x"C0000000";
    MEM_CLK_MHZ : real := 104.2
  );
  port (
    clk_i     : in  std_ulogic;   -- CPU clock
    rstn_i    : in  std_ulogic;
    mem_clk_i : in  std_logic;    -- SDRAM controller clock

    adr_i : in  std_ulogic_vector(31 downto 0);
    dat_i : in  std_ulogic_vector(31 downto 0);
    sel_i : in  std_ulogic_vector(3 downto 0);
    we_i  : in  std_ulogic;
    stb_i : in  std_ulogic;
    cyc_i : in  std_ulogic;
    dat_o : out std_ulogic_vector(31 downto 0);
    ack_o : out std_ulogic;
    err_o : out std_ulogic;

    ready_o : out std_ulogic;     -- SDRAM init done (CPU clock domain)

    sdram_a     : out unsigned(11 downto 0);
    sdram_ba    : out unsigned(1 downto 0);
    sdram_dq    : inout std_logic_vector(15 downto 0);
    sdram_cke   : out std_logic;
    sdram_cs_n  : out std_logic;
    sdram_ras_n : out std_logic;
    sdram_cas_n : out std_logic;
    sdram_we_n  : out std_logic;
    sdram_dqml  : out std_logic;
    sdram_dqmh  : out std_logic
  );
end entity;

architecture rtl of neorv32_sdram_xbus is

  constant INIT_CYCLES : natural := natural(ceil((200000.0 + 4000.0) * MEM_CLK_MHZ / 1000.0)) + 64;

  -- CPU domain
  signal hit        : std_ulogic;
  signal busy       : std_ulogic;
  signal req_tgl    : std_logic := '0';
  signal ack_s1, ack_s2, ack_seen : std_logic := '0';
  signal rdy_s1, rdy_s2 : std_logic := '0';
  signal adr_w      : unsigned(20 downto 0) := (others => '0');
  signal dat_w      : std_logic_vector(31 downto 0) := (others => '0');
  signal be_w       : std_logic_vector(3 downto 0) := (others => '0');
  signal we_w       : std_logic := '0';

  -- memory domain
  signal rst_s1, rst_s2 : std_logic := '0';   -- synchronized rstn
  signal req_s1, req_s2, req_seen : std_logic := '0';
  signal ack_tgl    : std_logic := '0';
  signal rd_data    : std_logic_vector(31 downto 0) := (others => '0');
  signal init_cnt   : natural range 0 to INIT_CYCLES := 0;
  signal ready_m    : std_logic := '0';

  type mstate_t is (M_IDLE, M_WAIT_ACK, M_WAIT_VALID);
  signal mstate     : mstate_t := M_IDLE;

  signal c_reset, c_req, c_ack, c_valid : std_logic;
  signal c_q        : std_logic_vector(31 downto 0);

begin

  hit <= '1' when stb_i = '1' and cyc_i = '1' and adr_i(31 downto 23) = BASE(31 downto 23) else '0';

  ------------------------------------------------------------------
  -- CPU clock domain
  ------------------------------------------------------------------
  process (clk_i)
  begin
    if rising_edge(clk_i) then
      ack_o <= '0';
      err_o <= '0';
      ack_s1 <= ack_tgl;
      ack_s2 <= ack_s1;
      rdy_s1 <= ready_m;
      rdy_s2 <= rdy_s1;

      if rstn_i = '0' then
        busy     <= '0';
        req_tgl  <= '0';
        ack_seen <= ack_s2;
      else
        if busy = '1' then
          if ack_s2 /= ack_seen then
            ack_seen <= ack_s2;
            ack_o    <= '1';
            dat_o    <= std_ulogic_vector(rd_data);
            busy     <= '0';
          end if;
        elsif hit = '1' then
          if rdy_s2 = '0' then
            err_o <= '1';
          else
            adr_w   <= unsigned(adr_i(22 downto 2));
            dat_w   <= std_logic_vector(dat_i);
            be_w    <= std_logic_vector(sel_i);
            we_w    <= std_logic(we_i);
            req_tgl <= not req_tgl;
            busy    <= '1';
          end if;
        end if;
      end if;
    end if;
  end process;

  ready_o <= rdy_s2;

  ------------------------------------------------------------------
  -- Memory clock domain
  ------------------------------------------------------------------
  c_reset <= not rst_s2;

  process (mem_clk_i)
  begin
    if rising_edge(mem_clk_i) then
      rst_s1  <= std_logic(rstn_i);
      rst_s2  <= rst_s1;
      req_s1  <= req_tgl;
      req_s2  <= req_s1;

      if rst_s2 = '0' then
        mstate   <= M_IDLE;
        c_req    <= '0';
        init_cnt <= 0;
        ready_m  <= '0';
        req_seen <= req_s2;
        ack_tgl  <= ack_tgl;
      else
        if init_cnt /= INIT_CYCLES then
          init_cnt <= init_cnt + 1;
        else
          ready_m <= '1';
        end if;

        case mstate is
          when M_IDLE =>
            if req_s2 /= req_seen then
              req_seen <= req_s2;
              c_req    <= '1';
              mstate   <= M_WAIT_ACK;
            end if;

          when M_WAIT_ACK =>
            if c_ack = '1' then
              c_req <= '0';
              if we_w = '1' then
                ack_tgl <= not ack_tgl;
                mstate  <= M_IDLE;
              else
                mstate  <= M_WAIT_VALID;
              end if;
            end if;

          when M_WAIT_VALID =>
            if c_valid = '1' then
              rd_data <= c_q;
              ack_tgl <= not ack_tgl;
              mstate  <= M_IDLE;
            end if;
        end case;
      end if;
    end if;
  end process;

  u_ctrl : entity work.sdram_ctrl
    generic map (CLK_FREQ => MEM_CLK_MHZ)
    port map (
      reset => c_reset,
      clk   => mem_clk_i,
      addr  => adr_w,
      data  => dat_w,
      be    => be_w,
      we    => we_w,
      req   => c_req,
      ack   => c_ack,
      valid => c_valid,
      q     => c_q,
      sdram_a     => sdram_a,
      sdram_ba    => sdram_ba,
      sdram_dq    => sdram_dq,
      sdram_cke   => sdram_cke,
      sdram_cs_n  => sdram_cs_n,
      sdram_ras_n => sdram_ras_n,
      sdram_cas_n => sdram_cas_n,
      sdram_we_n  => sdram_we_n,
      sdram_dqml  => sdram_dqml,
      sdram_dqmh  => sdram_dqmh
    );

end architecture;
