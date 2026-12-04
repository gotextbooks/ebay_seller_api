# frozen_string_literal: true

require 'spec_helper'
require 'logger'
require 'tempfile'

RSpec.describe EbaySellerApi do
  def scopes
    %w[
      https://api.ebay.com/oauth/api_scope/sell.inventory
      https://api.ebay.com/oauth/api_scope/sell.fulfillment
      https://api.ebay.com/oauth/api_scope/commerce.notification.subscription
    ]
  end

  def scope_param
    scopes.join(' ')
  end

  before do
    described_class.configure do |config|
      config.client_id = 'test_client_id'
      config.client_secret = 'test_client_secret'
      config.ru_name = 'test_ru_name'
      config.scopes = scopes
      config.environment = :sandbox
      config.refresh_token = 'test_refresh_token'
      config.listing_schema_version = '1235'
      config.order_report_schema_version = '1355'
      config.order_ack_schema_version = '1.0'
      config.logger = nil
    end
    described_class.reset!
    EbaySellerApi::OAuth2.tokens.clear

    stub_request(:post, %r{/identity/v1/oauth2/token}).to_return(
      status: 200,
      headers: { 'Content-Type' => 'application/json' },
      body: {
        'access_token' => 'access_token',
        'expires_in' => 7200
      }.to_json
    )
  end

  def zip_file(files)
    Zip::OutputStream.write_buffer do |stream|
      files.each do |name, content|
        stream.put_next_entry(name)
        stream.write(content)
      end
    end.string
  end

  def inventory_tasks
    EbaySellerApi::Resources::Tasks.new(EbaySellerApi::Client.new)
  end

  def ebay_result_file
    File.binread(File.expand_path('fixtures/ebay_result_file.zip', __dir__))
  end

  describe '.configure' do
    it 'uses the sandbox URLs for the sandbox environment' do
      expect(described_class.config.api_url).to eq('https://api.sandbox.ebay.com')
      expect(described_class.config.authorize_endpoint).to eq('https://auth.sandbox.ebay.com/oauth2/authorize')
    end

    it 'uses the production URLs for the production environment' do
      described_class.config.environment = :production

      expect(described_class.config.api_url).to eq('https://api.ebay.com')
      expect(described_class.config.authorize_endpoint).to eq('https://auth.ebay.com/oauth2/authorize')
      expect(described_class.config.introspect_endpoint).to eq('https://api.ebay.com/identity/v1/oauth2/token/introspect')
    end

    it 'does not require scopes' do
      described_class.config.scopes = nil

      expect { EbaySellerApi::Client.new }.not_to raise_error
    end
  end

  describe '.oauth' do
    let(:oauth) { described_class.oauth }

    describe '#generate_auth_url' do
      it "returns eBay's consent page URL asking for the configured scopes" do
        url = oauth.generate_auth_url(state: 'xyz state')

        expect(url).to eq(
          'https://auth.sandbox.ebay.com/oauth2/authorize?client_id=test_client_id&redirect_uri=test_ru_name' \
          '&response_type=code&state=xyz%20state' \
          '&scope=https%3A%2F%2Fapi.ebay.com%2Foauth%2Fapi_scope%2Fsell.inventory' \
          '%20https%3A%2F%2Fapi.ebay.com%2Foauth%2Fapi_scope%2Fsell.fulfillment' \
          '%20https%3A%2F%2Fapi.ebay.com%2Foauth%2Fapi_scope%2Fcommerce.notification.subscription'
        )
      end

      it 'asks for the given scopes instead' do
        url = oauth.generate_auth_url(scope: 'https://api.ebay.com/oauth/api_scope/sell.inventory')

        expect(url).to end_with('&scope=https%3A%2F%2Fapi.ebay.com%2Foauth%2Fapi_scope%2Fsell.inventory')
      end

      it 'requires scopes' do
        described_class.config.scopes = nil

        expect { oauth.generate_auth_url }.to raise_error(ArgumentError, 'scopes is required.')
      end
    end

    describe '#obtain_token' do
      let!(:token_request) do
        stub_request(:post, %r{/identity/v1/oauth2/token}).to_return(
          status: 200,
          headers: { 'Content-Type' => 'application/json' },
          body: {
            'access_token' => 'user_access_token',
            'expires_in' => 7200,
            'refresh_token' => 'user_refresh_token'
          }.to_json
        )
      end

      it 'exchanges the code with basic auth and returns the tokens' do
        form = nil
        token_request.with do |req|
          form = URI.decode_www_form(req.body).to_h
        end

        tokens = oauth.obtain_token('the_code')

        expect(a_request(:post, %r{/identity/v1/oauth2/token}).with(basic_auth: %w[test_client_id test_client_secret]))
          .to have_been_made.once
        expect(form).to eq('grant_type' => 'authorization_code', 'code' => 'the_code', 'redirect_uri' => 'test_ru_name')
        expect(tokens['refresh_token']).to eq('user_refresh_token')
      end

      it 'refreshes with the obtained refresh token for the configured scopes' do
        oauth.obtain_token('the_code')
        oauth.access_token

        expect(a_request(:post, %r{/identity/v1/oauth2/token})
          .with(body: { 'grant_type' => 'refresh_token', 'refresh_token' => 'user_refresh_token',
                        'scope' => scope_param }))
          .to have_been_made.once
      end
    end

    describe '#access_token' do
      it 'refreshes with the configured refresh token' do
        form = nil
        token_request = stub_request(:post, %r{/identity/v1/oauth2/token}).with do |req|
          form = URI.decode_www_form(req.body).to_h
        end.to_return(
          status: 200,
          headers: { 'Content-Type' => 'application/json' },
          body: { 'access_token' => 'access_token', 'expires_in' => 7200 }.to_json
        )

        expect(oauth.access_token).to eq('access_token')

        expect(token_request).to have_been_made.once
        expect(form).to eq('grant_type' => 'refresh_token', 'refresh_token' => 'test_refresh_token',
                           'scope' => scope_param)
      end

      it 'keeps the access token in memory until it expires' do
        oauth.access_token
        oauth.access_token
        travel_to(2.hours.from_now - 59.seconds) { oauth.access_token }

        expect(a_request(:post, %r{/identity/v1/oauth2/token})).to have_been_made.twice
      end

      it 'reuses a valid access token after reset!' do
        oauth.access_token
        described_class.reset!

        expect(described_class.oauth.access_token).to eq('access_token')
        expect(a_request(:post, %r{/identity/v1/oauth2/token})).to have_been_made.once
      end

      it 'refreshes after reset! once the access token has expired' do
        oauth.access_token
        described_class.reset!

        travel_to(2.hours.from_now) { described_class.oauth.access_token }

        expect(a_request(:post, %r{/identity/v1/oauth2/token})).to have_been_made.twice
      end

      it 'uses a new config.refresh_token after reset!' do
        oauth.access_token
        described_class.config.refresh_token = 'new_refresh_token'
        described_class.reset!

        described_class.oauth.access_token

        token_request = a_request(:post, %r{/identity/v1/oauth2/token})
        expect(token_request.with(body: hash_including('refresh_token' => 'new_refresh_token'))).to have_been_made.once
      end

      it 'requires a refresh token' do
        described_class.config.refresh_token = nil
        described_class.reset!

        expect do
          oauth.access_token
        end.to raise_error(ArgumentError, 'refresh_token is required to request an access token')
      end

      it 'requires scopes before requesting a token' do
        described_class.config.scopes = []

        expect { oauth.access_token }.to raise_error(ArgumentError, 'scopes is required to request an access token')
        expect { oauth.refresh_user_access_token }
          .to raise_error(ArgumentError, 'scopes is required to request an access token')
        expect(a_request(:post, %r{/identity/v1/oauth2/token})).not_to have_been_made
      end
    end

    describe '#consented_scopes' do
      let!(:introspect_request) do
        stub_request(:post, 'https://api.sandbox.ebay.com/identity/v1/oauth2/token/introspect').to_return(
          status: 200,
          headers: { 'Content-Type' => 'application/json' },
          body: { 'active' => true, 'scope' => scopes.join(' ') }.to_json
        )
      end

      it 'introspects an access token refreshed without a scope' do
        expect(oauth.consented_scopes).to eq(scopes)

        expect(a_request(:post, 'https://api.sandbox.ebay.com/identity/v1/oauth2/token')
          .with(body: { 'grant_type' => 'refresh_token', 'refresh_token' => 'test_refresh_token' },
                basic_auth: %w[test_client_id test_client_secret])).to have_been_made.once
        expect(introspect_request
          .with(body: { 'token' => 'access_token', 'token_type_hint' => 'access_token' },
                basic_auth: %w[test_client_id test_client_secret])).to have_been_made.once
      end

      it 'returns no scopes for an inactive token' do
        stub_request(:post, 'https://api.sandbox.ebay.com/identity/v1/oauth2/token/introspect').to_return(
          status: 200,
          headers: { 'Content-Type' => 'application/json' },
          body: { 'active' => false }.to_json
        )

        expect(oauth.consented_scopes).to eq([])
      end

      it 'requires a refresh token' do
        described_class.config.refresh_token = nil
        described_class.reset!

        expect { described_class.oauth.consented_scopes }
          .to raise_error(EbaySellerApi::Error, 'Failed to look up the consented scopes. refresh_token is not set.')
        expect(a_request(:post, %r{/identity/v1/oauth2/token})).not_to have_been_made
      end
    end

    describe '#applicatin_access_token' do
      let!(:token_request) do
        stub_request(:post, %r{/identity/v1/oauth2/token}).to_return(
          status: 200,
          headers: { 'Content-Type' => 'application/json' },
          body: { 'access_token' => 'application_access_token', 'expires_in' => 7200 }.to_json
        )
      end

      it 'requests a client credentials token with the default scope' do
        form = nil
        token_request.with do |req|
          form = URI.decode_www_form(req.body).to_h
        end

        expect(oauth.application_access_token).to eq('application_access_token')
        expect(token_request).to have_been_made.once
        expect(form).to eq('grant_type' => 'client_credentials', 'scope' => 'https://api.ebay.com/oauth/api_scope')
      end

      it 'keeps the application_access_token in memory until it expires' do
        oauth.application_access_token
        oauth.application_access_token
        travel_to(2.hours.from_now - 59.seconds) { oauth.application_access_token }

        expect(token_request).to have_been_made.twice
      end

      it 'reuses a valid application_access_token after reset!' do
        oauth.application_access_token
        described_class.reset!

        expect(described_class.oauth.application_access_token).to eq('application_access_token')
        expect(token_request).to have_been_made.once
      end

      it 'requests a new application_access_token when refresh is true' do
        oauth.application_access_token
        oauth.application_access_token(refresh: true)

        expect(token_request).to have_been_made.twice
      end

      it 'does not require a refresh token' do
        described_class.config.refresh_token = nil
        described_class.reset!

        expect(described_class.oauth.application_access_token).to eq('application_access_token')
      end
    end
  end

  describe 'requests' do
    let!(:api_request) do
      stub_request(:get, %r{/sell/fulfillment/v1/order}).to_return(
        headers: { 'Content-Type' => 'application/json' },
        body: { 'orders' => [] }.to_json
      )
    end

    it 'sends the eBay headers and the access token' do
      headers = nil
      api_request.with do |req|
        headers = req.headers
      end

      described_class.orders.get_orders

      expect(headers).to include(
        'Authorization' => 'Bearer access_token',
        'X-Ebay-C-Marketplace-Id' => 'EBAY_US',
        'Accept-Language' => 'en-US',
        'Content-Language' => 'en-US'
      )
    end

    it 'returns the Faraday response with the JSON body parsed' do
      response = described_class.orders.get_orders

      expect(response).to be_a(Faraday::Response)
      expect(response.body).to eq('orders' => [])
    end

    it 'refreshes the access token and retries once when eBay rejects it' do
      stub_request(:post, %r{/identity/v1/oauth2/token}).to_return(
        { status: 200, headers: { 'Content-Type' => 'application/json' },
          body: { 'access_token' => 'old', 'expires_in' => 7200 }.to_json },
        { status: 200, headers: { 'Content-Type' => 'application/json' },
          body: { 'access_token' => 'new', 'expires_in' => 7200 }.to_json }
      )
      stub_request(:get, %r{/sell/fulfillment/v1/order}).with(headers: { 'Authorization' => 'Bearer old' }).to_return(
        status: 401,
        headers: { 'Content-Type' => 'application/json' },
        body: { 'errors' => [{ 'errorId' => 1001, 'message' => 'Invalid access token' }] }.to_json
      )

      described_class.orders.get_orders

      expect(api_request.with(headers: { 'Authorization' => 'Bearer new' })).to have_been_made.once
      expect(a_request(:post, %r{/identity/v1/oauth2/token})
        .with(body: hash_including('scope' => scope_param))).to have_been_made.twice
    end

    it 'raises a status-based error when an error body is invalid JSON' do
      stub_request(:get, %r{/sell/fulfillment/v1/order}).to_return(
        status: 503,
        headers: { 'Content-Type' => 'application/json' },
        body: '{not json'
      )

      expect { described_class.orders.get_orders }.to raise_error(EbaySellerApi::ApiError::ServerError, /Invalid JSON/)
    end

    it 'raises NetworkError on timeouts' do
      stub_request(:get, %r{/sell/fulfillment/v1/order}).to_timeout

      expect { described_class.orders.get_orders }.to raise_error(EbaySellerApi::ApiError::NetworkError)
    end
  end

  describe 'logging' do
    let(:output) { StringIO.new }

    before do
      described_class.config.logger = Logger.new(output)
    end

    it 'filters tokens out of token requests and responses' do
      stub_request(:post, %r{/identity/v1/oauth2/token}).to_return(
        status: 200,
        headers: { 'Content-Type' => 'application/json' },
        body: { 'access_token' => 'secret_access', 'refresh_token' => 'secret_refresh', 'expires_in' => 7200 }.to_json
      )

      described_class.oauth.refresh_user_access_token

      expect(output.string).to include('"refresh_token" => "[FILTERED]"', '"access_token" => "[FILTERED]"')
      expect(output.string).not_to include('test_refresh_token', 'secret_access', 'secret_refresh')
    end

    it 'filters the token out of introspection requests' do
      stub_request(:post, %r{/token/introspect}).to_return(
        status: 200,
        headers: { 'Content-Type' => 'application/json' },
        body: { 'active' => true, 'scope' => scope_param }.to_json
      )

      described_class.oauth.consented_scopes

      expect(output.string).to include('"token" => "[FILTERED]"')
      expect(output.string).not_to include('test_refresh_token', '"token" => "access_token"')
    end

    it 'logs requests without the Authorization header' do
      stub_request(:get, %r{/sell/fulfillment/v1/order})

      described_class.orders.get_orders

      expect(output.string).to include('eBay API Request: GET https://api.sandbox.ebay.com/sell/fulfillment/v1/order')
      expect(output.string).not_to include('Bearer access_token')
    end

    it "logs response headers, such as a created task's Location" do
      stub_request(:post, %r{/sell/feed/v1/task$}).to_return(
        status: 202,
        headers: { 'Location' => 'https://api.sandbox.ebay.com/sell/feed/v1/task/task-1' }
      )

      inventory_tasks.create_task({ feedType: 'LMS_ADD_FIXED_PRICE_ITEM' })

      expect(output.string).to include('Response Headers:', 'https://api.sandbox.ebay.com/sell/feed/v1/task/task-1')
    end

    it 'logs file downloads by size only' do
      stub_request(:get, %r{/download_result_file}).to_return(
        headers: { 'Content-Type' => 'application/octet-stream' },
        body: ebay_result_file
      )

      inventory_tasks.get_result_file('task-1')

      expect(output.string).to include('Response Body: [binary 700 bytes]')
      expect(output.string).not_to include('VerifyAddFixedPriceItemRequest')
    end
  end

  describe 'OAuth scopes' do
    let(:xml_file) do
      Tempfile.new(['feed', '.xml']).tap do |tempfile|
        tempfile.write('<BulkDataExchangeRequests/>')
        tempfile.close
      end
    end

    before do
      stub_request(:any, %r{/sell/}).to_return(
        status: 202,
        headers: { 'Location' => 'https://api.sandbox.ebay.com/sell/feed/v1/task/task-1' }
      )
    end

    after { xml_file.unlink }

    def refreshed_scopes
      requests = WebMock::RequestRegistry.instance.requested_signatures.hash.flat_map { |request, count| [request] * count }
      requests.select { |request| request.uri.path.end_with?('/oauth2/token') }
              .map { |request| URI.decode_www_form(request.body).to_h['scope'] }
    end

    it 'shares one access token for the configured scopes across resources' do
      described_class.listings.submit_feed(xml_file.path, 'LMS_ADD_FIXED_PRICE_ITEM')
      described_class.orders.get_orders
      described_class.tasks.get_inventory_tasks

      expect(refreshed_scopes).to eq([scope_param])
    end

    it 'refreshes the access token once it expires' do
      described_class.orders.get_orders

      travel_to(2.hours.from_now) { described_class.listings.get_listing_status('task-1') }

      expect(refreshed_scopes).to eq([scope_param, scope_param])
    end

    it 'requests a new access token when config.scopes changes' do
      described_class.orders.get_orders
      described_class.config.scopes = ['https://api.ebay.com/oauth/api_scope/sell.fulfillment']

      described_class.orders.get_orders

      expect(refreshed_scopes).to eq([scope_param, 'https://api.ebay.com/oauth/api_scope/sell.fulfillment'])
    end
  end

  describe '.listings' do
    let(:listings) { described_class.listings }

    it 'returns a listings resource' do
      expect(listings).to be_a(EbaySellerApi::Resources::Listings)
    end

    describe '#submit_feed' do
      let(:xml) { %(<?xml version="1.0" encoding="UTF-8"?>\n<BulkDataExchangeRequests></BulkDataExchangeRequests>\n) }
      let(:file) do
        Tempfile.new(['AddFixedPriceItem', '.xml']).tap do |tempfile|
          tempfile.write(xml)
          tempfile.close
        end
      end
      let!(:create_task_request) do
        stub_request(:post, %r{/sell/feed/v1/task$}).to_return(
          status: 202,
          headers: { 'Location' => 'https://api.sandbox.ebay.com/sell/feed/v1/task/task-1' }
        )
      end
      let!(:upload_file_request) do
        stub_request(:post, %r{/sell/feed/v1/task/task-1/upload_file})
      end

      after { file.unlink }

      it 'creates a task with the feed type and the listing schema version' do
        body = nil
        create_task_request.with do |req|
          body = JSON.parse(req.body)
        end

        listings.submit_feed(file.path, 'LMS_ADD_FIXED_PRICE_ITEM')

        expect(create_task_request).to have_been_made.once
        expect(body).to eq('feedType' => 'LMS_ADD_FIXED_PRICE_ITEM', 'schemaVersion' => '1235')
      end

      it 'uploads the XML file as multipart form data' do
        request = nil
        upload_file_request.with do |req|
          request = req
        end
        file_name = File.basename(file.path)

        listings.submit_feed(file.path, 'LMS_ADD_FIXED_PRICE_ITEM')

        expect(upload_file_request).to have_been_made.once
        expect(request.headers['Content-Type']).to start_with('multipart/form-data; boundary=')
        expect(request.body.b).to include(
          %(name="fileName"\r\n\r\n#{file_name}\r\n),
          %(name="name"\r\n\r\nfile\r\n),
          %(name="type"\r\n\r\nform-data\r\n),
          %(name="file"; filename="#{file_name}"\r\nContent-Type: text/xml\r\n\r\n#{xml}\r\n)
        )
      end

      it 'returns the task ID' do
        expect(listings.submit_feed(file.path, 'LMS_ADD_FIXED_PRICE_ITEM')).to eq('task-1')
      end

      it 'raises without uploading when eBay sends no Location header' do
        stub_request(:post, %r{/sell/feed/v1/task$}).to_return(status: 202)

        expect { listings.submit_feed(file.path, 'LMS_ADD_FIXED_PRICE_ITEM') }
          .to raise_error(EbaySellerApi::Error, /missing location header/)
        expect(upload_file_request).not_to have_been_made
      end

      it 'raises the original error with the task ID when the upload fails' do
        stub_request(:post, %r{/sell/feed/v1/task/task-1/upload_file}).to_return(status: 500)

        expect { listings.submit_feed(file.path, 'LMS_ADD_FIXED_PRICE_ITEM') }
          .to raise_error(EbaySellerApi::ApiError::ServerError) { |error|
            expect(error).to be_a(EbaySellerApi::FeedUploadError)
            expect(error.task_id).to eq('task-1')
          }
      end

      it 'raises FeedFileError with the task ID when the file is missing' do
        expect { listings.submit_feed('/no/such/feed.xml', 'LMS_ADD_FIXED_PRICE_ITEM') }
          .to raise_error(EbaySellerApi::FeedFileError) { |error|
            expect(error).to be_a(EbaySellerApi::Error)
            expect(error).to be_a(EbaySellerApi::FeedUploadError)
            expect(error.task_id).to eq('task-1')
            expect(error.cause).to be_a(Errno::ENOENT)
          }
      end
    end

    describe '#get_listing_status' do
      let!(:api_request) do
        stub_request(:get, %r{/sell/feed/v1/task/task-1$}).to_return(
          headers: { 'Content-Type' => 'application/json' },
          body: { 'taskId' => 'task-1', 'status' => 'COMPLETED' }.to_json
        )
      end

      it 'gets the task' do
        response = listings.get_listing_status('task-1')

        expect(api_request).to have_been_made.once
        expect(response.body['status']).to eq('COMPLETED')
      end

      it 'requires a task ID' do
        expect { listings.get_listing_status('') }.to raise_error(ArgumentError, "task_id can't be blank")
      end
    end

    describe '#get_listing_result_file' do
      it "returns the XML inside eBay's result zip" do
        stub_request(:get, %r{/sell/feed/v1/task/task-1/download_result_file}).to_return(
          headers: { 'Content-Type' => 'application/octet-stream' },
          body: ebay_result_file
        )

        response = listings.get_listing_result_file('task-1')

        expect(response.body).to start_with('<?xml version="1.0" encoding="UTF-8"?>')
        expect(response.body).to include('<Ack>Failure</Ack>', '<ShortMessage>Specified SKU is in use</ShortMessage>')
        expect(response.body.encoding).to eq(Encoding::UTF_8)
      end

      it 'returns a body that is not a zip unchanged' do
        stub_request(:get, %r{/sell/feed/v1/task/task-1/download_result_file}).to_return(
          headers: { 'Content-Type' => 'text/xml' },
          body: '<BulkDataExchangeResponses/>'
        )

        expect(listings.get_listing_result_file('task-1').body).to eq('<BulkDataExchangeResponses/>')
      end

      it 'requires a task ID' do
        expect { listings.get_listing_result_file(nil) }.to raise_error(ArgumentError, "task_id can't be blank")
      end
    end
  end

  describe '.orders' do
    let(:orders) { described_class.orders }

    it 'returns an orders resource' do
      expect(orders).to be_a(EbaySellerApi::Resources::Orders)
    end

    describe '#get_orders' do
      let!(:api_request) do
        stub_request(:get, %r{/sell/fulfillment/v1/order}).to_return(
          headers: { 'Content-Type' => 'application/json' },
          body: { 'orders' => [] }.to_json
        )
      end

      it 'sends request with no query parameters' do
        uri = nil
        api_request.with do |req|
          uri = req.uri
        end

        orders.get_orders

        expect(api_request).to have_been_made.once

        params = uri.query_values
        expect(params).to be_nil
      end

      it 'sends the params as the query string' do
        uri = nil
        api_request.with do |req|
          uri = req.uri
        end

        orders.get_orders(filter: 'value', orderIds: '1,2', limit: 50, offset: 100, fieldGroups: 'TAX_BREAKDOWN')

        expect(api_request).to have_been_made.once
        expect(uri.query_values).to eq(
          'filter' => 'value', 'orderIds' => '1,2', 'limit' => '50', 'offset' => '100', 'fieldGroups' => 'TAX_BREAKDOWN'
        )
      end
    end

    describe '#get_order' do
      let!(:api_request) do
        stub_request(:get, %r{/sell/fulfillment/v1/order/12-34}).to_return(
          headers: { 'Content-Type' => 'application/json' },
          body: { 'orderId' => '12-34' }.to_json
        )
      end

      it 'sends request for the order' do
        response = orders.get_order('12-34')

        expect(api_request).to have_been_made.once
        expect(response.body['orderId']).to eq('12-34')
      end

      it 'sets the fieldGroups query parameter' do
        uri = nil
        api_request.with do |req|
          uri = req.uri
        end

        orders.get_order('12-34', fieldGroups: 'value')

        params = uri.query_values
        expect(params['fieldGroups']).to eq('value')
      end
    end

    describe '#issue_refund' do
      let(:refund_body) do
        {
          reasonForRefund: 'OTHER_ADJUSTMENT',
          refundItems: [{ lineItemId: '10-1', refundAmount: { value: '5.00', currency: 'USD' } }]
        }
      end

      let!(:api_request) do
        stub_request(:post, %r{/sell/fulfillment/v1/order/12-34/issue_refund$}).to_return(
          headers: { 'Content-Type' => 'application/json' },
          body: { 'refundId' => '5000', 'refundStatus' => 'PENDING' }.to_json
        )
      end

      it 'posts the refund body for the order' do
        body = nil
        api_request.with do |req|
          body = JSON.parse(req.body)
        end

        response = orders.issue_refund('12-34', refund_body)

        expect(api_request).to have_been_made.once
        expect(body).to eq(refund_body.deep_stringify_keys)
        expect(response.body).to eq('refundId' => '5000', 'refundStatus' => 'PENDING')
      end

      [nil, '', ' '].each do |blank|
        it "rejects order_id #{blank.inspect} without sending a request" do
          expect { orders.issue_refund(blank, refund_body) }
            .to raise_error(ArgumentError, 'Missing required argument: order_id')
          expect(api_request).not_to have_been_made
        end
      end
    end

    describe '#create_order_report_task' do
      let!(:api_request) do
        stub_request(:post, %r{/sell/feed/v1/order_task$}).to_return(
          status: 202,
          headers: { 'Location' => 'https://api.sandbox.ebay.com/sell/feed/v1/order_task/task-7' }
        )
      end

      it 'creates an LMS_ORDER_REPORT task with the filter criteria' do
        body = nil
        api_request.with do |req|
          body = JSON.parse(req.body)
        end

        orders.create_order_report_task(
          creationDateRange: { from: '2026-10-06T00:00:00.000Z', to: '2026-10-16T00:00:00.000Z' },
          orderStatus: 'ACTIVE'
        )

        expect(api_request).to have_been_made.once
        expect(body).to eq(
          'feedType' => 'LMS_ORDER_REPORT',
          'schemaVersion' => '1355',
          'filterCriteria' => {
            'creationDateRange' => { 'from' => '2026-10-06T00:00:00.000Z', 'to' => '2026-10-16T00:00:00.000Z' },
            'orderStatus' => 'ACTIVE'
          }
        )
      end

      it 'leaves out filterCriteria when there are no filters' do
        body = nil
        api_request.with do |req|
          body = JSON.parse(req.body)
        end

        orders.create_order_report_task

        expect(body).to eq('feedType' => 'LMS_ORDER_REPORT', 'schemaVersion' => '1355')
      end

      it 'returns the task ID' do
        expect(orders.create_order_report_task).to eq('task-7')
      end
    end

    describe '#get_order_report_task' do
      let!(:api_request) do
        stub_request(:get, %r{/sell/feed/v1/order_task/task-7$}).to_return(
          headers: { 'Content-Type' => 'application/json' },
          body: { 'taskId' => 'task-7', 'status' => 'COMPLETED' }.to_json
        )
      end

      it 'gets the order task' do
        response = orders.get_order_report_task('task-7')

        expect(api_request).to have_been_made.once
        expect(response.body['status']).to eq('COMPLETED')
      end

      it 'requires a task ID' do
        expect { orders.get_order_report_task(' ') }.to raise_error(ArgumentError, "task_id can't be blank")
      end
    end

    describe '#get_order_report_tasks' do
      let!(:api_request) do
        stub_request(:get, %r{/sell/feed/v1/order_task}).to_return(
          headers: { 'Content-Type' => 'application/json' },
          body: { 'tasks' => [] }.to_json
        )
      end

      it 'sets the feed_type query parameter' do
        uri = nil
        api_request.with do |req|
          uri = req.uri
        end

        orders.get_order_report_tasks

        params = uri.query_values
        expect(params).to eq('feed_type' => 'LMS_ORDER_REPORT')
      end

      it 'sets the look_back_days query parameter' do
        uri = nil
        api_request.with do |req|
          uri = req.uri
        end

        orders.get_order_report_tasks(look_back_days: 'value')

        params = uri.query_values
        expect(params['look_back_days']).to eq('value')
      end

      it 'sends a single feed_type for string-keyed params' do
        uri = nil
        api_request.with do |req|
          uri = req.uri
        end

        orders.get_order_report_tasks('feed_type' => 'LMS_ACTIVE_INVENTORY_REPORT')

        expect(uri.query).to eq('feed_type=LMS_ORDER_REPORT')
      end
    end

    describe '#get_order_report_result_file' do
      it 'returns the XML inside the result zip' do
        xml = '<BulkDataExchangeResponses><OrderReportResponse/></BulkDataExchangeResponses>'
        stub_request(:get, %r{/sell/feed/v1/task/task-7/download_result_file}).to_return(
          headers: { 'Content-Type' => 'application/octet-stream' },
          body: zip_file('report.xml' => xml)
        )

        expect(orders.get_order_report_result_file('task-7').body).to eq(xml)
      end
    end

    describe '#submit_order_acknowledgement' do
      let(:file) do
        Tempfile.new(['OrderAck', '.xml']).tap do |tempfile|
          tempfile.write('<BulkDataExchangeRequests/>')
          tempfile.close
        end
      end
      let!(:create_task_request) do
        stub_request(:post, %r{/sell/feed/v1/task$}).to_return(
          status: 202,
          headers: { 'Location' => 'https://api.sandbox.ebay.com/sell/feed/v1/task/task-8' }
        )
      end
      let!(:upload_file_request) do
        stub_request(:post, %r{/sell/feed/v1/task/task-8/upload_file})
      end

      after { file.unlink }

      it 'uploads the file as an LMS_ORDER_ACK task' do
        body = nil
        create_task_request.with do |req|
          body = JSON.parse(req.body)
        end

        task_id = orders.submit_order_acknowledgement(file.path)

        expect(task_id).to eq('task-8')
        expect(body).to eq('feedType' => 'LMS_ORDER_ACK', 'schemaVersion' => '1.0')
        expect(upload_file_request).to have_been_made.once
      end
    end
  end

  describe '.returns' do
    let(:returns) { described_class.returns }

    it 'returns a returns resource' do
      expect(returns).to be_a(EbaySellerApi::Resources::Returns)
    end

    it 'reads a return with an IAF token' do
      api_request = stub_request(:get, %r{/post-order/v2/return/5000123456$})
                    .with(headers: { 'Authorization' => 'IAF access_token' })
                    .to_return(headers: { 'Content-Type' => 'application/json' }, body: { summary: {} }.to_json)

      expect(returns.get_return('5000123456').body).to eq('summary' => {})
      expect(api_request).to have_been_made.once
    end

    it 'reads a return with field groups' do
      api_request = stub_request(:get, %r{/post-order/v2/return/5000123456\?fieldgroups=SUMMARY$})

      returns.get_return('5000123456', fieldgroups: 'SUMMARY')

      expect(api_request).to have_been_made.once
    end

    it 'searches returns' do
      api_request = stub_request(:get, %r{/post-order/v2/return/search\?limit=200&offset=0&states=RETURN_REQUESTED$})
                    .with(headers: { 'Authorization' => 'IAF access_token' })
                    .to_return(headers: { 'Content-Type' => 'application/json' }, body: { members: [] }.to_json)

      response = returns.search_returns(states: 'RETURN_REQUESTED', limit: 200, offset: 0)

      expect(response.body).to eq('members' => [])
      expect(api_request).to have_been_made.once
    end

    it 'decides a return' do
      api_request = stub_request(:post, %r{/post-order/v2/return/5000123456/decide$})
                    .with(body: { decision: 'APPROVE' }.to_json, headers: { 'Authorization' => 'IAF access_token' })

      returns.decide('5000123456', decision: 'APPROVE')

      expect(api_request).to have_been_made.once
    end

    it 'refunds a return' do
      refund_body = { refundDetail: { totalAmount: { value: 10.0, currency: 'USD' } } }
      api_request = stub_request(:post, %r{/post-order/v2/return/5000123456/issue_refund$})
                    .with(body: refund_body.to_json, headers: { 'Authorization' => 'IAF access_token' })
                    .to_return(headers: { 'Content-Type' => 'application/json' },
                               body: { refundStatus: 'SUCCESS' }.to_json)

      expect(returns.issue_refund('5000123456', refund_body).body).to eq('refundStatus' => 'SUCCESS')
      expect(api_request).to have_been_made.once
    end

    it 'escalates a return to eBay' do
      escalate_body = { reason: 'ITEM_RECEIVED_IN_DIFFERENT_CONDITION', comments: { content: 'Water damage' } }
      api_request = stub_request(:post, %r{/post-order/v2/return/5000123456/escalate$})
                    .with(body: escalate_body.to_json, headers: { 'Authorization' => 'IAF access_token' })
                    .to_return(headers: { 'Content-Type' => 'application/json' },
                               body: { caseId: '5100000001' }.to_json)

      expect(returns.escalate('5000123456', escalate_body).body).to eq('caseId' => '5100000001')
      expect(api_request).to have_been_made.once
    end

    it 'keeps Bearer tokens for the other APIs' do
      api_request = stub_request(:get, %r{/sell/fulfillment/v1/order/1$})
                    .with(headers: { 'Authorization' => 'Bearer access_token' })

      described_class.orders.get_order('1')

      expect(api_request).to have_been_made.once
    end

    [nil, '', ' '].each do |blank|
      it "rejects return_id #{blank.inspect} on every method without sending a request" do
        expect { returns.get_return(blank) }.to raise_error(ArgumentError, 'Missing required argument: return_id')
        expect { returns.decide(blank, decision: 'APPROVE') }
          .to raise_error(ArgumentError, 'Missing required argument: return_id')
        expect { returns.issue_refund(blank, {}) }.to raise_error(ArgumentError, 'Missing required argument: return_id')
        expect { returns.escalate(blank, {}) }.to raise_error(ArgumentError, 'Missing required argument: return_id')
        expect(a_request(:any, %r{/post-order/})).not_to have_been_made
      end
    end
  end

  describe '.notifications' do
    let(:notifications) { described_class.notifications }
    let(:notification) { 'https://api.sandbox.ebay.com/commerce/notification/v1' }

    before do
      stub_request(:post, %r{/identity/v1/oauth2/token})
        .with(body: hash_including('grant_type' => 'client_credentials'))
        .to_return(
          status: 200,
          headers: { 'Content-Type' => 'application/json' },
          body: { 'access_token' => 'application_access_token', 'expires_in' => 7200 }.to_json
        )
    end

    it 'returns a notifications resource' do
      expect(notifications).to be_a(EbaySellerApi::Resources::Notifications)
    end

    {
      [:update_config, :put, '/config'] => [{ alertEmail: 'alerts@example.com' }],
      [:get_destinations, :get, '/destination'] => [],
      [:create_destination, :post, '/destination'] => [{ name: 'willamette' }],
      [:get_destination, :get, '/destination/destination-1'] => ['destination-1'],
      [:update_destination, :put, '/destination/destination-1'] => ['destination-1', { status: 'DISABLED' }],
      [:delete_destination, :delete, '/destination/destination-1'] => ['destination-1'],
      [:get_topic, :get, '/topic/ORDER_CONFIRMATION'] => ['ORDER_CONFIRMATION'],
      [:get_public_key, :get, '/public_key/key-1'] => ['key-1']
    }.each do |(method_name, verb, path), arguments|
      describe "##{method_name}" do
        it "sends #{verb.upcase} #{path} with the application access token" do
          api_request = stub_request(verb, "#{notification}#{path}")
                        .with(headers: { 'Authorization' => 'Bearer application_access_token' })

          notifications.public_send(method_name, *arguments)

          expect(api_request).to have_been_made.once
        end
      end
    end

    {
      [:get_subscriptions, :get, '/subscription'] => [],
      [:create_subscription, :post, '/subscription'] => [{ topicId: 'ORDER_CONFIRMATION' }],
      [:get_subscription, :get, '/subscription/subscription-1'] => ['subscription-1'],
      [:update_subscription, :put, '/subscription/subscription-1'] => ['subscription-1', { status: 'DISABLED' }],
      [:delete_subscription, :delete, '/subscription/subscription-1'] => ['subscription-1'],
      [:enable_subscription, :post, '/subscription/subscription-1/enable'] => ['subscription-1'],
      [:disable_subscription, :post, '/subscription/subscription-1/disable'] => ['subscription-1'],
      [:test_subscription, :post, '/subscription/subscription-1/test'] => ['subscription-1']
    }.each do |(method_name, verb, path), arguments|
      describe "##{method_name}" do
        it "sends #{verb.upcase} #{path} with the user access token" do
          api_request = stub_request(verb, "#{notification}#{path}")
                        .with(headers: { 'Authorization' => 'Bearer access_token' })

          notifications.public_send(method_name, *arguments)

          expect(api_request).to have_been_made.once
        end
      end
    end

    context 'without config.scopes' do
      before do
        described_class.config.scopes = nil
        described_class.config.refresh_token = nil
      end

      it 'gets a topic with only the application access token' do
        api_request = stub_request(:get, "#{notification}/topic/ORDER_CONFIRMATION")
                      .with(headers: { 'Authorization' => 'Bearer application_access_token' })

        notifications.get_topic('ORDER_CONFIRMATION')

        expect(api_request).to have_been_made.once
        expect(a_request(:post, %r{/identity/v1/oauth2/token})
          .with(body: hash_including('grant_type' => 'client_credentials',
                                     'scope' => 'https://api.ebay.com/oauth/api_scope'))).to have_been_made.once
      end

      it 'raises before a seller request' do
        described_class.config.refresh_token = 'test_refresh_token'

        expect { notifications.get_subscription('subscription-1') }
          .to raise_error(ArgumentError, 'scopes is required to request an access token')
        expect(a_request(:any, %r{/commerce/notification/})).not_to have_been_made
      end
    end

    it 'sends the request body as JSON' do
      body = nil
      stub_request(:post, "#{notification}/subscription").with do |req|
        body = JSON.parse(req.body)
      end

      notifications.create_subscription(
        topicId: 'ORDER_CONFIRMATION',
        destinationId: 'destination-1',
        status: 'ENABLED',
        payload: { format: 'JSON', schemaVersion: '1.0', deliveryProtocol: 'HTTPS' }
      )

      expect(body).to eq(
        'topicId' => 'ORDER_CONFIRMATION',
        'destinationId' => 'destination-1',
        'status' => 'ENABLED',
        'payload' => { 'format' => 'JSON', 'schemaVersion' => '1.0', 'deliveryProtocol' => 'HTTPS' }
      )
    end

    it 'sends the list query params' do
      api_request = stub_request(:get, "#{notification}/subscription")
                    .with(query: { 'limit' => '20', 'continuation_token' => 'next-page' })

      notifications.get_subscriptions(limit: 20, continuation_token: 'next-page')

      expect(api_request).to have_been_made.once
    end

    it 'sends the destination list query params' do
      api_request = stub_request(:get, "#{notification}/destination")
                    .with(query: { 'limit' => '20', 'continuation_token' => 'next-page' })

      notifications.get_destinations(limit: 20, continuation_token: 'next-page')

      expect(api_request).to have_been_made.once
    end

    it 'sends the update body as JSON' do
      body = nil
      stub_request(:put, "#{notification}/subscription/subscription-1").with do |req|
        body = JSON.parse(req.body)
      end

      notifications.update_subscription('subscription-1', status: 'DISABLED', destinationId: 'destination-2')

      expect(body).to eq('status' => 'DISABLED', 'destinationId' => 'destination-2')
    end

    it 'requests a new application access token and retries once when eBay rejects it' do
      stub_request(:post, %r{/identity/v1/oauth2/token})
        .with(body: hash_including('grant_type' => 'client_credentials'))
        .to_return(
          { status: 200, headers: { 'Content-Type' => 'application/json' },
            body: { 'access_token' => 'old', 'expires_in' => 7200 }.to_json },
          { status: 200, headers: { 'Content-Type' => 'application/json' },
            body: { 'access_token' => 'new', 'expires_in' => 7200 }.to_json }
        )
      stub_request(:get, "#{notification}/public_key/key-1")
        .with(headers: { 'Authorization' => 'Bearer old' })
        .to_return(
          status: 401,
          headers: { 'Content-Type' => 'application/json' },
          body: { 'errors' => [{ 'errorId' => 1001, 'message' => 'Invalid access token' }] }.to_json
        )
      api_request = stub_request(:get, "#{notification}/public_key/key-1")
                    .with(headers: { 'Authorization' => 'Bearer new' })

      notifications.get_public_key('key-1')

      expect(api_request).to have_been_made.once
    end

    {
      get_destination: :destination_id,
      delete_destination: :destination_id,
      get_topic: :topic_id,
      get_subscription: :subscription_id,
      delete_subscription: :subscription_id,
      enable_subscription: :subscription_id,
      disable_subscription: :subscription_id,
      test_subscription: :subscription_id,
      get_public_key: :public_key_id
    }.each do |method_name, id_name|
      it "requires the #{id_name} for ##{method_name}" do
        expect do
          notifications.public_send(method_name, ' ')
        end.to raise_error(ArgumentError, "Missing required argument: #{id_name}")
      end
    end

    it 'requires the destination_id for #update_destination' do
      expect do
        notifications.update_destination(' ', status: 'DISABLED')
      end.to raise_error(ArgumentError, 'Missing required argument: destination_id')
    end

    it 'requires the subscription_id for #update_subscription' do
      expect do
        notifications.update_subscription(' ', status: 'DISABLED')
      end.to raise_error(ArgumentError, 'Missing required argument: subscription_id')
    end

    describe 'Resources::Notifications.created_id' do
      it 'returns the ID from the Location header' do
        stub_request(:post, "#{notification}/destination").to_return(
          status: 201,
          headers: { 'Location' => "#{notification}/destination/destination-1" }
        )

        response = notifications.create_destination(name: 'willamette')

        expect(EbaySellerApi::Resources::Notifications.created_id(response)).to eq('destination-1')
      end

      it 'returns nil without a Location header' do
        stub_request(:post, "#{notification}/destination").to_return(status: 201)

        response = notifications.create_destination(name: 'willamette')

        expect(EbaySellerApi::Resources::Notifications.created_id(response)).to be_nil
      end
    end
  end

  describe '.tasks' do
    let(:tasks) { inventory_tasks }
    let(:feed) { 'https://api.sandbox.ebay.com/sell/feed/v1' }

    it 'returns a tasks resource' do
      expect(tasks).to be_a(EbaySellerApi::Resources::Tasks)
    end

    {
      get_order_tasks: '/order_task',
      get_inventory_tasks: '/inventory_task',
      get_schedules: '/schedule',
      get_schedule_templates: '/schedule_template',
      get_tasks: '/task'
    }.each do |method_name, path|
      describe "##{method_name}" do
        let!(:api_request) do
          stub_request(:get, "#{feed}#{path}").with(query: hash_including({}))
        end

        it 'sends request with no query parameters' do
          uri = nil
          api_request.with do |req|
            uri = req.uri
          end

          tasks.public_send(method_name)

          expect(api_request).to have_been_made.once

          params = uri.query_values
          expect(params).to be_nil
        end

        it 'sets the feed_type query parameter' do
          uri = nil
          api_request.with do |req|
            uri = req.uri
          end

          tasks.public_send(method_name, feed_type: 'value')

          params = uri.query_values
          expect(params['feed_type']).to eq('value')
        end
      end
    end

    {
      [:create_order_task, :post, '/order_task'] => [{ feedType: 'LMS_ORDER_REPORT' }],
      [:get_order_task, :get, '/order_task/task-1'] => ['task-1'],
      [:create_inventory_task, :post, '/inventory_task'] => [{ feedType: 'LMS_ACTIVE_INVENTORY_REPORT' }],
      [:get_inventory_task, :get, '/inventory_task/task-1'] => ['task-1'],
      [:create_schedule, :post, '/schedule'] => [{ feedType: 'LMS_ORDER_REPORT' }],
      [:get_schedule, :get, '/schedule/schedule-1'] => ['schedule-1'],
      [:update_schedule, :put, '/schedule/schedule-1'] => ['schedule-1', { scheduleName: 'name' }],
      [:delete_schedule, :delete, '/schedule/schedule-1'] => ['schedule-1'],
      [:get_schedule_template, :get, '/schedule_template/template-1'] => ['template-1'],
      [:create_task, :post, '/task'] => [{ feedType: 'LMS_ADD_FIXED_PRICE_ITEM' }],
      [:get_task, :get, '/task/task-1'] => ['task-1']
    }.each do |(method_name, verb, path), arguments|
      describe "##{method_name}" do
        it "sends #{verb.upcase} #{path}" do
          api_request = stub_request(verb, "#{feed}#{path}")

          tasks.public_send(method_name, *arguments)

          expect(api_request).to have_been_made.once
        end
      end
    end

    {
      get_result_file: '/task/task-1/download_result_file',
      get_input_file: '/task/task-1/download_input_file',
      get_latest_result_file: '/schedule/task-1/download_result_file'
    }.each do |method_name, path|
      describe "##{method_name}" do
        it 'returns the file as binary' do
          stub_request(:get, "#{feed}#{path}").to_return(
            headers: { 'Content-Type' => 'application/octet-stream' },
            body: ebay_result_file
          )

          body = tasks.public_send(method_name, 'task-1').body

          expect(body).to eq(ebay_result_file)
          expect(body.encoding).to eq(Encoding::BINARY)
        end
      end
    end

    describe '#upload_file' do
      let(:boundary) { '----EbaySellerApi00000000000000000000000000000000' }
      let(:xml) { %(<?xml version="1.0" encoding="UTF-8"?>\n<BulkDataExchangeRequests></BulkDataExchangeRequests>\n) }
      let(:xml_file) do
        Tempfile.new(['feed', '.xml']).tap do |tempfile|
          tempfile.write(xml)
          tempfile.close
        end
      end

      before do
        allow(SecureRandom).to receive(:hex).with(16).and_return('0' * 32)
      end

      after { xml_file.unlink }

      it 'sends exactly the multipart request eBay documents' do
        request = nil
        api_request = stub_request(:post, "#{feed}/task/task-1/upload_file").with do |req|
          request = req
        end
        file = EbaySellerApi::MultipartBody.new(
          file_path: xml_file.path,
          file_name: 'feed.xml',
          content_type: 'text/xml',
          fields: { fileName: 'feed.xml', name: 'file', type: 'form-data' }
        )

        tasks.upload_file('task-1', file)

        expect(api_request).to have_been_made.once
        expect(request.headers['Content-Type']).to eq("multipart/form-data; boundary=#{boundary}")
        expect(request.body.b).to eq(
          "--#{boundary}\r\n" \
          "Content-Disposition: form-data; name=\"fileName\"\r\n\r\nfeed.xml\r\n" \
          "--#{boundary}\r\n" \
          "Content-Disposition: form-data; name=\"name\"\r\n\r\nfile\r\n" \
          "--#{boundary}\r\n" \
          "Content-Disposition: form-data; name=\"type\"\r\n\r\nform-data\r\n" \
          "--#{boundary}\r\n" \
          "Content-Disposition: form-data; name=\"file\"; filename=\"feed.xml\"\r\n" \
          "Content-Type: text/xml\r\n" \
          "\r\n" \
          "#{xml}\r\n" \
          "--#{boundary}--\r\n".b
        )
      end
    end
  end
end
