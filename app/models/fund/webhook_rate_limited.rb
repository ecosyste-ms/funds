class Fund::WebhookRateLimited < StandardError
  DEFAULT_DELAY = 61.minutes.to_i

  attr_reader :retry_after

  def initialize(fund_id, header)
    @retry_after = self.class.delay(header)
    super("Open Collective rate limited webhook registration for fund #{fund_id}; retry after #{@retry_after} seconds")
  end

  def self.delay(header)
    seconds = if header.to_s.match?(/\A\d+\z/)
      header.to_i
    elsif header.present?
      (Time.httpdate(header) - Time.current).ceil
    end
    seconds.to_i.positive? ? seconds : DEFAULT_DELAY
  rescue ArgumentError
    DEFAULT_DELAY
  end
end
