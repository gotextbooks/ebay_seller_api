# frozen_string_literal: true

module EbaySellerApi
  module Resources
    class Returns < Base
      BASE_PATH = '/post-order/v2/return'

      def get_return(return_id, params = {})
        get(return_path(return_id), query: params)
      end

      def search_returns(params = {})
        get('/search', query: params)
      end

      def decide(return_id, body)
        post("#{return_path(return_id)}/decide", body)
      end

      def issue_refund(return_id, body)
        post("#{return_path(return_id)}/issue_refund", body)
      end

      def escalate(return_id, body)
        post("#{return_path(return_id)}/escalate", body)
      end

      private

      def return_path(return_id)
        require_id!(:return_id, return_id)

        "/#{segment(return_id)}"
      end

      def request(method, path, options)
        super(method, path, options.merge(auth_scheme: 'IAF'))
      end
    end
  end
end
