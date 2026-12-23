# webclient mock: records every POST (url, headers, body); answers with webclient_mock.code
import global
class webclient_mock_cls
  var posts, code
  def init() self.posts = [] self.code = 200 end
end
global.webclient_mock = webclient_mock_cls()
class webclient
  var url, headers
  def init() self.headers = {} end
  def set_timeouts(a, b) end
  def begin(u) self.url = u end
  def add_header(k, v) self.headers[k] = v end
  def POST(b) global.webclient_mock.posts.push({"url": self.url, "headers": self.headers, "body": b}) return global.webclient_mock.code end
  def close() end
end
global.webclient = webclient
return webclient
