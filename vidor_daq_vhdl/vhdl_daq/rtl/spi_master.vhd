-- spi_master: single channel, modes 0-3, runtime clock divider.
-- SCLK period = 2*(div+1) clk cycles. W in 2..32 (max frame).
-- nbits (1..W) = frame length per transfer; tx is right-aligned, rx result right-aligned.
library ieee;
use ieee.std_logic_1164.all;
use ieee.numeric_std.all;

entity spi_master is
  generic (W : positive := 8);
  port (
    clk   : in  std_logic;
    rst_n : in  std_logic;
    start : in  std_logic;
    cpol  : in  std_logic;
    cpha  : in  std_logic;
    div   : in  unsigned(15 downto 0);
    nbits : in  unsigned(5 downto 0);
    tx    : in  std_logic_vector(W-1 downto 0);
    rx    : out std_logic_vector(W-1 downto 0);
    busy  : out std_logic;
    done  : out std_logic;
    sclk  : out std_logic;
    cs_n  : out std_logic;
    mosi  : out std_logic;
    miso  : in  std_logic
  );
end entity;

architecture rtl of spi_master is
  signal divcnt  : unsigned(15 downto 0);
  signal edges   : unsigned(5 downto 0);
  signal shreg   : std_logic_vector(W-1 downto 0);
  signal rx_i    : std_logic_vector(W-1 downto 0);
  signal busy_i, sclk_i, cs_n_i, mosi_i : std_logic;
  signal lead, do_update, do_sample, last_edge : std_logic;
begin
  lead      <= not edges(0);
  do_update <= lead when cpha = '1' else not lead;
  do_sample <= not do_update;
  last_edge <= '1' when resize(edges, 7) = ((nbits & '0') - 1) else '0';

  rx   <= rx_i;
  busy <= busy_i;
  sclk <= sclk_i;
  cs_n <= cs_n_i;
  mosi <= mosi_i;

  process (clk, rst_n)
    variable v : unsigned(W-1 downto 0);
  begin
    if rst_n = '0' then
      busy_i <= '0'; done <= '0'; sclk_i <= '0'; cs_n_i <= '1'; mosi_i <= '0';
      divcnt <= (others => '0'); edges <= (others => '0');
      shreg  <= (others => '0'); rx_i <= (others => '0');
    elsif rising_edge(clk) then
      done <= '0';
      if busy_i = '0' then
        sclk_i <= cpol;
        if start = '1' then
          busy_i <= '1'; cs_n_i <= '0';
          divcnt <= (others => '0'); edges <= (others => '0');
          rx_i <= (others => '0');
          v := shift_left(unsigned(tx), W - to_integer(nbits));
          if cpha = '1' then
            shreg <= std_logic_vector(v);
          else
            mosi_i <= v(W-1);
            shreg  <= std_logic_vector(v(W-2 downto 0)) & '0';
          end if;
        end if;
      elsif divcnt = div then
        divcnt <= (others => '0');
        sclk_i <= not sclk_i;
        if do_sample = '1' then
          rx_i <= rx_i(W-2 downto 0) & miso;
        end if;
        if do_update = '1' then
          mosi_i <= shreg(W-1);
          shreg  <= shreg(W-2 downto 0) & '0';
        end if;
        if last_edge = '1' then
          busy_i <= '0'; done <= '1'; cs_n_i <= '1'; sclk_i <= cpol;
        else
          edges <= edges + 1;
        end if;
      else
        divcnt <= divcnt + 1;
      end if;
    end if;
  end process;
end architecture;