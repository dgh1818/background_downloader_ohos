#include <algorithm>
#include <atomic>
#include <cctype>
#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include <js_native_api.h>
#include <napi/native_api.h>

#include <arpa/inet.h>
#include <curl/curl.h>
#include <network/netmanager/net_connection.h>

namespace {

constexpr int32_t kLibraryVersion = 2;

constexpr int32_t kDispatchOk = 0;
constexpr int32_t kDispatchInvalidArgument = 1;
constexpr int32_t kDispatchCreateCallbackFailed = 2;
constexpr int32_t kDispatchThreadStartFailed = 3;
constexpr int32_t kDispatchDuplicateRequest = 4;
constexpr int32_t kDispatchRequestMissing = 5;

constexpr const char* kEventTypeProgress = "progress";
constexpr const char* kEventTypeSuccess = "success";
constexpr const char* kEventTypeFailure = "failure";
constexpr const char* kRemoteValidationHeader = "x-ohos-http-remote-validation";
constexpr const char* kRemoteValidationSkip = "skip";

enum class MultipartUploadEventType {
  kProgress,
  kSuccess,
  kFailure,
};

struct MultipartUploadEvent {
  MultipartUploadEventType type = MultipartUploadEventType::kFailure;
  int64_t request_id = 0;
  int64_t bytes_sent = 0;
  int64_t total_bytes = 0;
  int32_t status_code = 0;
  std::string headers_json;
  std::string body;
  std::string code;
  std::string message;
};

struct MultipartUploadTask {
  int64_t request_id = 0;
  std::string method;
  std::string url;
  std::string headers_json;
  std::string fields_json;
  std::string file_field_names_json;
  std::string file_paths_json;
  std::string file_names_json;
  std::string file_content_types_json;
  std::string ca_bundle_path;
  std::string cert_path;
  std::string key_path;
  std::string cert_type;
  std::string key_password;
  int32_t connect_timeout_ms = 0;
  int32_t read_timeout_ms = 0;
  int32_t wifi_net_id = 0;
  bool wifi_lost = false;
  std::chrono::steady_clock::time_point next_wifi_check{};
  int32_t wifi_bind_error = 0;
  std::atomic<bool> cancelled{false};
  std::atomic<bool> callback_closing{false};
  std::atomic<bool> callback_released{false};
  std::atomic<int64_t> last_uploaded_bytes{-1};
  std::atomic<int64_t> last_total_bytes{-1};
  napi_threadsafe_function event_handler = nullptr;
};

struct CurlResponse {
  std::string body;
  std::map<std::string, std::string> headers;
  long status_code = 0;
};

std::once_flag g_curl_init_once;
CURLcode g_curl_init_result = CURLE_OK;
std::atomic<int64_t> g_next_request_id{1};
std::mutex g_multipart_mutex;
std::map<int64_t, std::shared_ptr<MultipartUploadTask>> g_multipart_requests;

bool IsJsonWhitespace(char value) {
  return value == ' ' || value == '\n' || value == '\r' || value == '\t';
}

void SkipJsonWhitespace(const std::string& source, size_t* index) {
  while (*index < source.size() && IsJsonWhitespace(source[*index])) {
    ++(*index);
  }
}

bool ParseHexDigit(char value, uint32_t* digit) {
  if (value >= '0' && value <= '9') {
    *digit = static_cast<uint32_t>(value - '0');
    return true;
  }
  if (value >= 'a' && value <= 'f') {
    *digit = static_cast<uint32_t>(value - 'a' + 10);
    return true;
  }
  if (value >= 'A' && value <= 'F') {
    *digit = static_cast<uint32_t>(value - 'A' + 10);
    return true;
  }
  return false;
}

void AppendUtf8Codepoint(uint32_t codepoint, std::string* output) {
  if (codepoint <= 0x7F) {
    output->push_back(static_cast<char>(codepoint));
    return;
  }
  if (codepoint <= 0x7FF) {
    output->push_back(static_cast<char>(0xC0 | (codepoint >> 6)));
    output->push_back(static_cast<char>(0x80 | (codepoint & 0x3F)));
    return;
  }
  if (codepoint <= 0xFFFF) {
    output->push_back(static_cast<char>(0xE0 | (codepoint >> 12)));
    output->push_back(static_cast<char>(0x80 | ((codepoint >> 6) & 0x3F)));
    output->push_back(static_cast<char>(0x80 | (codepoint & 0x3F)));
    return;
  }
  output->push_back(static_cast<char>(0xF0 | (codepoint >> 18)));
  output->push_back(static_cast<char>(0x80 | ((codepoint >> 12) & 0x3F)));
  output->push_back(static_cast<char>(0x80 | ((codepoint >> 6) & 0x3F)));
  output->push_back(static_cast<char>(0x80 | (codepoint & 0x3F)));
}

bool ParseJsonString(const std::string& source, size_t* index, std::string* value) {
  if (*index >= source.size() || source[*index] != '"') {
    return false;
  }
  ++(*index);

  std::string output;
  while (*index < source.size()) {
    const char ch = source[*index];
    ++(*index);
    if (ch == '"') {
      *value = output;
      return true;
    }
    if (ch != '\\') {
      output.push_back(ch);
      continue;
    }
    if (*index >= source.size()) {
      return false;
    }

    const char escaped = source[*index];
    ++(*index);
    switch (escaped) {
      case '"':
      case '\\':
      case '/':
        output.push_back(escaped);
        break;
      case 'b':
        output.push_back('\b');
        break;
      case 'f':
        output.push_back('\f');
        break;
      case 'n':
        output.push_back('\n');
        break;
      case 'r':
        output.push_back('\r');
        break;
      case 't':
        output.push_back('\t');
        break;
      case 'u': {
        if (*index + 4 > source.size()) {
          return false;
        }
        uint32_t codepoint = 0;
        for (int i = 0; i < 4; ++i) {
          uint32_t digit = 0;
          if (!ParseHexDigit(source[*index + i], &digit)) {
            return false;
          }
          codepoint = (codepoint << 4) | digit;
        }
        *index += 4;
        AppendUtf8Codepoint(codepoint, &output);
        break;
      }
      default:
        return false;
    }
  }

  return false;
}

bool ParseJsonHeaderObject(
    const std::string& headers_json,
    std::vector<std::pair<std::string, std::string>>* headers_out,
    std::string* error) {
  size_t index = 0;
  SkipJsonWhitespace(headers_json, &index);
  if (index >= headers_json.size() || headers_json[index] != '{') {
    if (error != nullptr) {
      *error = "JSON must be an object.";
    }
    return false;
  }
  ++index;

  while (true) {
    SkipJsonWhitespace(headers_json, &index);
    if (index >= headers_json.size()) {
      if (error != nullptr) {
        *error = "JSON ended unexpectedly.";
      }
      return false;
    }
    if (headers_json[index] == '}') {
      ++index;
      SkipJsonWhitespace(headers_json, &index);
      if (index != headers_json.size()) {
        if (error != nullptr) {
          *error = "JSON has trailing content.";
        }
        return false;
      }
      return true;
    }

    std::string key;
    std::string value;
    if (!ParseJsonString(headers_json, &index, &key)) {
      if (error != nullptr) {
        *error = "Failed to parse a JSON key.";
      }
      return false;
    }

    SkipJsonWhitespace(headers_json, &index);
    if (index >= headers_json.size() || headers_json[index] != ':') {
      if (error != nullptr) {
        *error = "JSON key is missing a value separator.";
      }
      return false;
    }
    ++index;
    SkipJsonWhitespace(headers_json, &index);

    if (!ParseJsonString(headers_json, &index, &value)) {
      if (error != nullptr) {
        *error = "Failed to parse a JSON value.";
      }
      return false;
    }
    headers_out->push_back(std::make_pair(key, value));

    SkipJsonWhitespace(headers_json, &index);
    if (index >= headers_json.size()) {
      if (error != nullptr) {
        *error = "JSON ended unexpectedly after an entry.";
      }
      return false;
    }
    if (headers_json[index] == ',') {
      ++index;
      continue;
    }
    if (headers_json[index] == '}') {
      continue;
    }
    if (error != nullptr) {
      *error = "JSON has an unexpected token between entries.";
    }
    return false;
  }
}

bool ParseJsonStringArray(const std::string& source, std::vector<std::string>* values_out, std::string* error) {
  size_t index = 0;
  SkipJsonWhitespace(source, &index);
  if (index >= source.size() || source[index] != '[') {
    if (error != nullptr) {
      *error = "Expected a JSON array.";
    }
    return false;
  }
  ++index;

  while (true) {
    SkipJsonWhitespace(source, &index);
    if (index >= source.size()) {
      if (error != nullptr) {
        *error = "JSON array ended unexpectedly.";
      }
      return false;
    }
    if (source[index] == ']') {
      ++index;
      SkipJsonWhitespace(source, &index);
      if (index != source.size()) {
        if (error != nullptr) {
          *error = "JSON array has trailing content.";
        }
        return false;
      }
      return true;
    }

    std::string value;
    if (!ParseJsonString(source, &index, &value)) {
      if (error != nullptr) {
        *error = "Failed to parse a JSON string array entry.";
      }
      return false;
    }
    values_out->push_back(value);

    SkipJsonWhitespace(source, &index);
    if (index >= source.size()) {
      if (error != nullptr) {
        *error = "JSON array ended unexpectedly after an entry.";
      }
      return false;
    }
    if (source[index] == ',') {
      ++index;
      continue;
    }
    if (source[index] == ']') {
      continue;
    }
    if (error != nullptr) {
      *error = "JSON array has an unexpected token between entries.";
    }
    return false;
  }
}

std::string TrimAsciiWhitespace(const std::string& value) {
  size_t start = 0;
  size_t end = value.size();
  while (start < end && std::isspace(static_cast<unsigned char>(value[start])) != 0) {
    ++start;
  }
  while (end > start && std::isspace(static_cast<unsigned char>(value[end - 1])) != 0) {
    --end;
  }
  return value.substr(start, end - start);
}

bool ParseHttpStatusCode(const std::string& line, long* status_code_out) {
  if (status_code_out == nullptr) {
    return false;
  }

  const size_t first_space = line.find(' ');
  if (first_space == std::string::npos) {
    return false;
  }

  const size_t second_space = line.find(' ', first_space + 1);
  const std::string status_text = second_space == std::string::npos
      ? line.substr(first_space + 1)
      : line.substr(first_space + 1, second_space - first_space - 1);
  if (status_text.empty()) {
    return false;
  }

  char* end = nullptr;
  const long parsed_status = std::strtol(status_text.c_str(), &end, 10);
  if (end == nullptr || *end != '\0') {
    return false;
  }

  *status_code_out = parsed_status;
  return true;
}

std::string EscapeJsonString(const std::string& value) {
  std::string escaped;
  escaped.reserve(value.size() + 8);
  for (unsigned char ch : value) {
    switch (ch) {
      case '\\':
        escaped += "\\\\";
        break;
      case '"':
        escaped += "\\\"";
        break;
      case '\b':
        escaped += "\\b";
        break;
      case '\f':
        escaped += "\\f";
        break;
      case '\n':
        escaped += "\\n";
        break;
      case '\r':
        escaped += "\\r";
        break;
      case '\t':
        escaped += "\\t";
        break;
      default:
        if (ch < 0x20) {
          const char* hex = "0123456789abcdef";
          escaped += "\\u00";
          escaped.push_back(hex[(ch >> 4) & 0x0F]);
          escaped.push_back(hex[ch & 0x0F]);
        } else {
          escaped.push_back(static_cast<char>(ch));
        }
        break;
    }
  }
  return escaped;
}

std::string SerializeHeadersJson(const std::map<std::string, std::string>& headers) {
  std::string json = "{";
  bool first = true;
  for (const auto& entry : headers) {
    if (!first) {
      json.push_back(',');
    }
    first = false;
    json.push_back('"');
    json += EscapeJsonString(entry.first);
    json += "\":";
    json.push_back('"');
    json += EscapeJsonString(entry.second);
    json.push_back('"');
  }
  json.push_back('}');
  return json;
}

std::string ToLowerAscii(const std::string& value) {
  std::string lowered = value;
  for (char& ch : lowered) {
    ch = static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
  }
  return lowered;
}

void RemoveHeader(std::vector<std::pair<std::string, std::string>>* headers, const char* target_name) {
  if (headers == nullptr) {
    return;
  }

  const std::string target = ToLowerAscii(std::string(target_name));

  for (auto it = headers->begin(); it != headers->end();) {
    if (ToLowerAscii(it->first) == target) {
      it = headers->erase(it);
      continue;
    }
    ++it;
  }
}

bool ConsumeRemoteValidationSkip(std::vector<std::pair<std::string, std::string>>* headers) {
  if (headers == nullptr) {
    return false;
  }

  bool should_skip = false;
  for (auto it = headers->begin(); it != headers->end();) {
    if (ToLowerAscii(it->first) != kRemoteValidationHeader) {
      ++it;
      continue;
    }

    const std::string value = ToLowerAscii(TrimAsciiWhitespace(it->second));
    if (value == kRemoteValidationSkip || value == "true" || value == "1") {
      should_skip = true;
    }
    it = headers->erase(it);
  }
  return should_skip;
}

std::string NormalizeMethod(const std::string& method) {
  std::string upper = method;
  for (char& ch : upper) {
    ch = static_cast<char>(std::toupper(static_cast<unsigned char>(ch)));
  }
  return upper;
}

void EnsureCurlInitialized() {
  g_curl_init_result = curl_global_init(CURL_GLOBAL_DEFAULT);
}

bool HasCurlSupport(std::string* error) {
  std::call_once(g_curl_init_once, EnsureCurlInitialized);
  if (g_curl_init_result == CURLE_OK) {
    return true;
  }
  if (error != nullptr) {
    *error = curl_easy_strerror(g_curl_init_result);
  }
  return false;
}

void UnregisterMultipartRequest(int64_t request_id) {
  std::lock_guard<std::mutex> lock(g_multipart_mutex);
  g_multipart_requests.erase(request_id);
}

bool CancelMultipartRequestInternal(int64_t request_id) {
  std::shared_ptr<MultipartUploadTask> task;
  {
    std::lock_guard<std::mutex> lock(g_multipart_mutex);
    const auto it = g_multipart_requests.find(request_id);
    if (it == g_multipart_requests.end()) {
      return false;
    }
    task = it->second;
  }

  if (!task) {
    return false;
  }

  task->cancelled.store(true);
  return true;
}

size_t CurlWriteCallback(char* contents, size_t size, size_t count, void* user_data) {
  const size_t total_size = size * count;
  if (total_size == 0) {
    return 0;
  }

  auto* response = static_cast<CurlResponse*>(user_data);
  response->body.append(contents, total_size);
  return total_size;
}

size_t CurlHeaderCallback(char* contents, size_t size, size_t count, void* user_data) {
  const size_t total_size = size * count;
  if (total_size == 0) {
    return 0;
  }

  auto* response = static_cast<CurlResponse*>(user_data);
  std::string line(contents, total_size);
  if (line.rfind("HTTP/", 0) == 0) {
    response->headers.clear();
    long status_code = 0;
    if (ParseHttpStatusCode(line, &status_code)) {
      response->status_code = status_code;
    } else {
      response->status_code = 0;
    }
    return total_size;
  }

  line = TrimAsciiWhitespace(line);
  if (line.empty()) {
    return total_size;
  }

  const size_t separator_index = line.find(':');
  if (separator_index == std::string::npos) {
    return total_size;
  }

  const std::string key = TrimAsciiWhitespace(line.substr(0, separator_index));
  const std::string value = TrimAsciiWhitespace(line.substr(separator_index + 1));
  if (key.empty()) {
    return total_size;
  }

  auto existing = response->headers.find(key);
  if (existing == response->headers.end()) {
    response->headers[key] = value;
  } else if (!value.empty()) {
    if (!existing->second.empty()) {
      existing->second += ", ";
    }
    existing->second += value;
  }

  return total_size;
}

napi_value ReturnUndefined(napi_env env) {
  napi_value undefined;
  napi_get_undefined(env, &undefined);
  return undefined;
}

napi_value MakeInt32(napi_env env, int32_t value) {
  napi_value result;
  napi_create_int32(env, value, &result);
  return result;
}

std::string GetString(napi_env env, napi_value value) {
  if (value == nullptr) {
    return std::string();
  }

  size_t length = 0;
  if (napi_get_value_string_utf8(env, value, nullptr, 0, &length) != napi_ok) {
    return std::string();
  }

  std::string result(length, '\0');
  if (length == 0) {
    return result;
  }

  size_t copied = 0;
  if (napi_get_value_string_utf8(env, value, result.data(), length + 1, &copied) != napi_ok) {
    return std::string();
  }
  result.resize(copied);
  return result;
}

bool GetInt64Value(napi_env env, napi_value value, int64_t* out) {
  if (value == nullptr || out == nullptr) {
    return false;
  }
  return napi_get_value_int64(env, value, out) == napi_ok;
}

bool GetInt32Value(napi_env env, napi_value value, int32_t* out) {
  if (value == nullptr || out == nullptr) {
    return false;
  }
  return napi_get_value_int32(env, value, out) == napi_ok;
}

bool GetNamedProperty(napi_env env, napi_value object, const char* name, napi_value* value) {
  return napi_get_named_property(env, object, name, value) == napi_ok;
}

std::string GetNamedStringProperty(napi_env env, napi_value object, const char* name) {
  napi_value value = nullptr;
  if (!GetNamedProperty(env, object, name, &value)) {
    return std::string();
  }
  return GetString(env, value);
}

int64_t GetNamedInt64Property(napi_env env, napi_value object, const char* name) {
  napi_value value = nullptr;
  int64_t result = 0;
  if (!GetNamedProperty(env, object, name, &value)) {
    return result;
  }
  GetInt64Value(env, value, &result);
  return result;
}

int32_t GetNamedInt32Property(napi_env env, napi_value object, const char* name) {
  napi_value value = nullptr;
  int32_t result = 0;
  if (!GetNamedProperty(env, object, name, &value)) {
    return result;
  }
  GetInt32Value(env, value, &result);
  return result;
}

bool SetNamedProperty(napi_env env, napi_value object, const char* name, napi_value value) {
  return napi_set_named_property(env, object, name, value) == napi_ok;
}

bool SetNamedStringProperty(napi_env env, napi_value object, const char* name, const std::string& value) {
  napi_value napi_value_string;
  if (napi_create_string_utf8(env, value.c_str(), value.size(), &napi_value_string) != napi_ok) {
    return false;
  }
  return SetNamedProperty(env, object, name, napi_value_string);
}

bool SetNamedInt64Property(napi_env env, napi_value object, const char* name, int64_t value) {
  napi_value napi_value_int64;
  if (napi_create_int64(env, value, &napi_value_int64) != napi_ok) {
    return false;
  }
  return SetNamedProperty(env, object, name, napi_value_int64);
}

bool SetNamedInt32Property(napi_env env, napi_value object, const char* name, int32_t value) {
  napi_value napi_value_int32;
  if (napi_create_int32(env, value, &napi_value_int32) != napi_ok) {
    return false;
  }
  return SetNamedProperty(env, object, name, napi_value_int32);
}

std::unique_ptr<MultipartUploadEvent> MakeProgressEvent(int64_t request_id, int64_t bytes_sent, int64_t total_bytes) {
  std::unique_ptr<MultipartUploadEvent> event(new MultipartUploadEvent());
  event->type = MultipartUploadEventType::kProgress;
  event->request_id = request_id;
  event->bytes_sent = bytes_sent;
  event->total_bytes = total_bytes;
  return event;
}

std::unique_ptr<MultipartUploadEvent> MakeSuccessEvent(
    int64_t request_id,
    int32_t status_code,
    const std::string& headers_json,
    const std::string& body) {
  std::unique_ptr<MultipartUploadEvent> event(new MultipartUploadEvent());
  event->type = MultipartUploadEventType::kSuccess;
  event->request_id = request_id;
  event->status_code = status_code;
  event->headers_json = headers_json;
  event->body = body;
  return event;
}

std::unique_ptr<MultipartUploadEvent> MakeFailureEvent(
    int64_t request_id,
    const std::string& code,
    const std::string& message) {
  std::unique_ptr<MultipartUploadEvent> event(new MultipartUploadEvent());
  event->type = MultipartUploadEventType::kFailure;
  event->request_id = request_id;
  event->code = code;
  event->message = message;
  return event;
}

void FinalizeMultipartEventHandler(napi_env env, void* finalize_data, void* finalize_hint) {
  static_cast<void>(env);
  static_cast<void>(finalize_hint);

  auto* task_holder = static_cast<std::shared_ptr<MultipartUploadTask>*>(finalize_data);
  if (task_holder == nullptr) {
    return;
  }

  if (*task_holder) {
    (*task_holder)->callback_closing.store(true);
    (*task_holder)->cancelled.store(true);
    (*task_holder)->event_handler = nullptr;
  }

  delete task_holder;
}

void CallMultipartEventHandler(napi_env env, napi_value js_callback, void* context, void* data) {
  static_cast<void>(context);
  std::unique_ptr<MultipartUploadEvent> event(static_cast<MultipartUploadEvent*>(data));
  if (env == nullptr || js_callback == nullptr || !event) {
    return;
  }

  napi_value event_object;
  if (napi_create_object(env, &event_object) != napi_ok) {
    return;
  }

  switch (event->type) {
    case MultipartUploadEventType::kProgress:
      SetNamedStringProperty(env, event_object, "type", kEventTypeProgress);
      SetNamedInt64Property(env, event_object, "requestId", event->request_id);
      SetNamedInt64Property(env, event_object, "bytesSent", event->bytes_sent);
      SetNamedInt64Property(env, event_object, "totalBytes", event->total_bytes);
      break;
    case MultipartUploadEventType::kSuccess:
      SetNamedStringProperty(env, event_object, "type", kEventTypeSuccess);
      SetNamedInt64Property(env, event_object, "requestId", event->request_id);
      SetNamedInt32Property(env, event_object, "statusCode", event->status_code);
      SetNamedStringProperty(env, event_object, "headersJson", event->headers_json);
      SetNamedStringProperty(env, event_object, "body", event->body);
      break;
    case MultipartUploadEventType::kFailure:
      SetNamedStringProperty(env, event_object, "type", kEventTypeFailure);
      SetNamedInt64Property(env, event_object, "requestId", event->request_id);
      SetNamedStringProperty(env, event_object, "code", event->code);
      SetNamedStringProperty(env, event_object, "message", event->message);
      break;
  }

  napi_value undefined_value;
  napi_get_undefined(env, &undefined_value);
  napi_value args[] = {event_object};
  napi_call_function(env, undefined_value, js_callback, 1, args, nullptr);
}

bool QueueMultipartEvent(MultipartUploadTask* task, std::unique_ptr<MultipartUploadEvent> event) {
  if (task == nullptr || task->callback_closing.load()) {
    return false;
  }

  napi_threadsafe_function handler = task->event_handler;
  if (handler == nullptr) {
    return false;
  }

  MultipartUploadEvent* raw_event = event.release();
  const napi_status status = napi_call_threadsafe_function(handler, raw_event, napi_tsfn_nonblocking);
  if (status == napi_ok) {
    return true;
  }

  delete raw_event;
  if (status == napi_closing) {
    task->callback_closing.store(true);
    task->cancelled.store(true);
  }
  return false;
}

void ReleaseMultipartEventHandler(const std::shared_ptr<MultipartUploadTask>& task) {
  if (!task) {
    return;
  }

  bool expected = false;
  if (!task->callback_released.compare_exchange_strong(expected, true)) {
    return;
  }

  task->callback_closing.store(true);
  napi_threadsafe_function handler = task->event_handler;
  task->event_handler = nullptr;
  if (handler != nullptr) {
    napi_release_threadsafe_function(handler, napi_tsfn_release);
  }
}

bool IsDefaultWifi(int32_t net_id);

int CurlMultipartProgressCallback(
    void* client_data,
    curl_off_t download_total,
    curl_off_t download_now,
    curl_off_t upload_total,
    curl_off_t upload_now) {
  static_cast<void>(download_total);
  static_cast<void>(download_now);

  auto* task = static_cast<MultipartUploadTask*>(client_data);
  if (task == nullptr) {
    return 0;
  }

  if (task->cancelled.load() || task->wifi_lost) {
    return 1;
  }
  if (task->wifi_net_id > 0) {
    const auto now = std::chrono::steady_clock::now();
    if (now >= task->next_wifi_check) {
      task->next_wifi_check = now + std::chrono::seconds(1);
      if (!IsDefaultWifi(task->wifi_net_id)) {
        task->wifi_lost = true;
        return 1;
      }
    }
  }

  const int64_t bytes_sent = static_cast<int64_t>(upload_now);
  const int64_t total_bytes = static_cast<int64_t>(upload_total);
  if (task->last_uploaded_bytes.load() == bytes_sent && task->last_total_bytes.load() == total_bytes) {
    return 0;
  }

  task->last_uploaded_bytes.store(bytes_sent);
  task->last_total_bytes.store(total_bytes);
  if (!QueueMultipartEvent(task, MakeProgressEvent(task->request_id, bytes_sent, total_bytes)) && task->cancelled.load()) {
    return 1;
  }
  return task->cancelled.load() ? 1 : 0;
}

bool IsDefaultWifi(int32_t net_id) {
  NetConn_NetHandle network{};
  NetConn_NetCapabilities capabilities{};
  if (OH_NetConn_GetDefaultNet(&network) != 0 || network.netId != net_id ||
      OH_NetConn_GetNetCapabilities(&network, &capabilities) != 0) {
    return false;
  }
  const auto* bearers = capabilities.bearerTypes;
  const auto* end = bearers + std::clamp<int32_t>(capabilities.bearerTypesSize, 0, NETCONN_MAX_BEARER_TYPE_SIZE);
  const auto* caps = capabilities.netCaps;
  const auto* caps_end = caps + std::clamp<int32_t>(capabilities.netCapsSize, 0, NETCONN_MAX_CAP_SIZE);
  if (std::find(bearers, end, NETCONN_BEARER_WIFI) == end ||
      std::find(bearers, end, NETCONN_BEARER_CELLULAR) != end ||
      std::find(bearers, end, NETCONN_BEARER_VPN) != end ||
      std::find(caps, caps_end, NETCONN_NET_CAPABILITY_NOT_VPN) == caps_end) {
    return false;
  }

  // The system default handle excludes VPNs, even when an app uses one.
  NetConn_NetHandleList networks{};
  if (OH_NetConn_GetAllNets(&networks) != 0 || networks.netHandleListSize > NETCONN_MAX_NET_SIZE) {
    return false;
  }
  bool default_is_connected = false;
  for (int32_t index = 0; index < networks.netHandleListSize; ++index) {
    auto& connected = networks.netHandles[index];
    if (connected.netId == net_id) {
      default_is_connected = true;
      continue;
    }
    if (OH_NetConn_GetNetCapabilities(&connected, &capabilities) != 0) {
      return false;
    }
    const auto* connected_end = bearers +
        std::clamp<int32_t>(capabilities.bearerTypesSize, 0, NETCONN_MAX_BEARER_TYPE_SIZE);
    if (std::find(bearers, connected_end, NETCONN_BEARER_VPN) != connected_end) {
      return false;
    }
  }
  return default_is_connected;
}

int BindWifiSocket(void* data, curl_socket_t fd, curlsocktype purpose) {
  auto* task = static_cast<MultipartUploadTask*>(data);
  if (purpose != CURLSOCKTYPE_IPCXN || task->cancelled.load() || task->wifi_lost) {
    return CURL_SOCKOPT_ERROR;
  }
  if (!IsDefaultWifi(task->wifi_net_id)) {
    task->wifi_lost = true;
    return CURL_SOCKOPT_ERROR;
  }
  NetConn_NetHandle network{task->wifi_net_id};
  task->wifi_bind_error = OH_NetConn_BindSocket(fd, &network);
  return task->wifi_bind_error == 0 ? CURL_SOCKOPT_OK : CURL_SOCKOPT_ERROR;
}

// Do not let a redirect or proxy fall back to DNS on the system default route.
int RejectDefaultResolver(void*, void*, void*) {
  return 1;
}

bool ResolveWifiHost(const MultipartUploadTask& task, curl_slist** resolve) {
  std::unique_ptr<CURLU, decltype(&curl_url_cleanup)> url(curl_url(), &curl_url_cleanup);
  char* raw_host = nullptr;
  if (!url || curl_url_set(url.get(), CURLUPART_URL, task.url.c_str(), 0) != CURLUE_OK ||
      curl_url_get(url.get(), CURLUPART_HOST, &raw_host, 0) != CURLUE_OK) {
    return false;
  }
  std::unique_ptr<char, decltype(&curl_free)> host(raw_host, &curl_free);
  in_addr ipv4{};
  if (raw_host[0] == '[') {
    return true;
  }
  char* raw_port = nullptr;
  if (curl_url_get(url.get(), CURLUPART_PORT, &raw_port, CURLU_DEFAULT_PORT) != CURLUE_OK) {
    return false;
  }
  std::unique_ptr<char, decltype(&curl_free)> port(raw_port, &curl_free);
  std::string entry = std::string(raw_host) + ":" + raw_port + ":";
  if (inet_pton(AF_INET, raw_host, &ipv4) == 1) {
    entry += raw_host;
    return (*resolve = curl_slist_append(nullptr, entry.c_str())) != nullptr;
  }
  addrinfo hints{};
  hints.ai_socktype = SOCK_STREAM;
  addrinfo* raw_addresses = nullptr;
  if (OH_NetConn_GetAddrInfo(raw_host, raw_port, &hints, &raw_addresses, task.wifi_net_id) != 0) {
    return false;
  }
  std::unique_ptr<addrinfo, decltype(&OH_NetConn_FreeDnsResult)>
      addresses(raw_addresses, &OH_NetConn_FreeDnsResult);
  const size_t prefix_size = entry.size();
  for (auto* address = addresses.get(); address != nullptr; address = address->ai_next) {
    char numeric[NI_MAXHOST]{};
    const bool ipv6 = address->ai_family == AF_INET6;
    if (address->ai_addr != nullptr &&
        getnameinfo(address->ai_addr, address->ai_addrlen, numeric, sizeof(numeric),
                    nullptr, 0, NI_NUMERICHOST) == 0) {
      if (entry.size() != prefix_size) {
        entry += ',';
      }
      entry += ipv6 ? "[" + std::string(numeric) + "]" : numeric;
    }
  }
  return entry.size() != prefix_size && (*resolve = curl_slist_append(nullptr, entry.c_str())) != nullptr;
}

void PerformCurlMultipartRequest(const std::shared_ptr<MultipartUploadTask>& task) {
  if (!task) {
    return;
  }

  const int64_t request_id = task->request_id;
  const auto fail_request = [&](const std::string& code, const std::string& message) {
    QueueMultipartEvent(task.get(), MakeFailureEvent(request_id, code, message));
    UnregisterMultipartRequest(request_id);
    ReleaseMultipartEventHandler(task);
  };

  std::string curl_error_message;
  if (!HasCurlSupport(&curl_error_message)) {
    fail_request("UPLOAD_CURL_INIT_FAILED", curl_error_message);
    return;
  }

  std::unique_ptr<CURL, decltype(&curl_easy_cleanup)> handle(curl_easy_init(), &curl_easy_cleanup);
  if (!handle) {
    fail_request("UPLOAD_CURL_INIT_FAILED", "Failed to create a libcurl easy handle.");
    return;
  }

  std::vector<std::pair<std::string, std::string>> parsed_headers;
  if (!task->headers_json.empty() && task->headers_json != "{}") {
    std::string header_parse_error;
    if (!ParseJsonHeaderObject(task->headers_json, &parsed_headers, &header_parse_error)) {
      fail_request("UPLOAD_HEADERS_INVALID", header_parse_error);
      return;
    }
  }

  std::vector<std::pair<std::string, std::string>> parsed_fields;
  if (!task->fields_json.empty() && task->fields_json != "{}") {
    std::string fields_parse_error;
    if (!ParseJsonHeaderObject(task->fields_json, &parsed_fields, &fields_parse_error)) {
      fail_request("UPLOAD_FIELDS_INVALID", fields_parse_error);
      return;
    }
  }

  std::vector<std::string> file_field_names;
  std::vector<std::string> file_paths;
  std::vector<std::string> file_names;
  std::vector<std::string> file_content_types;
  std::string parse_error;
  if (!ParseJsonStringArray(task->file_field_names_json, &file_field_names, &parse_error)) {
    fail_request("UPLOAD_FILES_INVALID", parse_error);
    return;
  }
  if (!ParseJsonStringArray(task->file_paths_json, &file_paths, &parse_error)) {
    fail_request("UPLOAD_FILES_INVALID", parse_error);
    return;
  }
  if (!ParseJsonStringArray(task->file_names_json, &file_names, &parse_error)) {
    fail_request("UPLOAD_FILES_INVALID", parse_error);
    return;
  }
  if (!ParseJsonStringArray(task->file_content_types_json, &file_content_types, &parse_error)) {
    fail_request("UPLOAD_FILES_INVALID", parse_error);
    return;
  }
  if (file_paths.empty() || file_field_names.size() != file_paths.size() ||
      file_names.size() != file_paths.size() || file_content_types.size() != file_paths.size()) {
    fail_request("UPLOAD_FILES_INVALID", "Multipart file arrays must be non-empty and the same length.");
    return;
  }

  RemoveHeader(&parsed_headers, "Content-Type");
  RemoveHeader(&parsed_headers, "Content-Length");
  const bool skip_remote_validation = ConsumeRemoteValidationSkip(&parsed_headers);

  curl_slist* raw_headers = nullptr;
  for (const auto& header : parsed_headers) {
    if (header.first.empty()) {
      continue;
    }
    const std::string header_line = header.first + ": " + header.second;
    raw_headers = curl_slist_append(raw_headers, header_line.c_str());
  }
  std::unique_ptr<curl_slist, decltype(&curl_slist_free_all)> request_headers(raw_headers, &curl_slist_free_all);

  std::unique_ptr<curl_mime, decltype(&curl_mime_free)> mime(curl_mime_init(handle.get()), &curl_mime_free);
  if (!mime) {
    fail_request("UPLOAD_MULTIPART_INIT_FAILED", "Failed to create a libcurl MIME payload.");
    return;
  }

  for (const auto& field : parsed_fields) {
    if (field.first.empty()) {
      continue;
    }

    curl_mimepart* field_part = curl_mime_addpart(mime.get());
    if (field_part == nullptr) {
      fail_request("UPLOAD_MULTIPART_INIT_FAILED", "Failed to create a multipart form field.");
      return;
    }
    if (curl_mime_name(field_part, field.first.c_str()) != CURLE_OK ||
        curl_mime_data(field_part, field.second.c_str(), CURL_ZERO_TERMINATED) != CURLE_OK) {
      fail_request("UPLOAD_MULTIPART_INIT_FAILED", "Failed to configure a multipart form field.");
      return;
    }
  }

  for (size_t index = 0; index < file_paths.size(); ++index) {
    curl_mimepart* file_part = curl_mime_addpart(mime.get());
    if (file_part == nullptr) {
      fail_request("UPLOAD_MULTIPART_INIT_FAILED", "Failed to create a multipart file part.");
      return;
    }
    if (curl_mime_name(file_part, file_field_names[index].c_str()) != CURLE_OK ||
        curl_mime_filedata(file_part, file_paths[index].c_str()) != CURLE_OK) {
      fail_request("UPLOAD_MULTIPART_INIT_FAILED", "Failed to configure a multipart file part.");
      return;
    }
    if (!file_names[index].empty() && curl_mime_filename(file_part, file_names[index].c_str()) != CURLE_OK) {
      fail_request("UPLOAD_MULTIPART_INIT_FAILED", "Failed to set a multipart filename.");
      return;
    }
    if (!file_content_types[index].empty() &&
        curl_mime_type(file_part, file_content_types[index].c_str()) != CURLE_OK) {
      fail_request("UPLOAD_MULTIPART_INIT_FAILED", "Failed to set a multipart content type.");
      return;
    }
  }

  CurlResponse response;
  char error_buffer[CURL_ERROR_SIZE] = {0};
  curl_easy_setopt(handle.get(), CURLOPT_ERRORBUFFER, error_buffer);
  curl_easy_setopt(handle.get(), CURLOPT_NOSIGNAL, 1L);
  curl_easy_setopt(handle.get(), CURLOPT_FOLLOWLOCATION, 1L);
  curl_easy_setopt(handle.get(), CURLOPT_MAXREDIRS, 10L);
  curl_easy_setopt(handle.get(), CURLOPT_ACCEPT_ENCODING, "");
  curl_easy_setopt(handle.get(), CURLOPT_URL, task->url.c_str());
  curl_easy_setopt(handle.get(), CURLOPT_WRITEFUNCTION, CurlWriteCallback);
  curl_easy_setopt(handle.get(), CURLOPT_WRITEDATA, &response);
  curl_easy_setopt(handle.get(), CURLOPT_HEADERFUNCTION, CurlHeaderCallback);
  curl_easy_setopt(handle.get(), CURLOPT_HEADERDATA, &response);
  curl_easy_setopt(handle.get(), CURLOPT_NOPROGRESS, 0L);
  curl_easy_setopt(handle.get(), CURLOPT_XFERINFOFUNCTION, CurlMultipartProgressCallback);
  curl_easy_setopt(handle.get(), CURLOPT_XFERINFODATA, task.get());
  curl_easy_setopt(handle.get(), CURLOPT_MIMEPOST, mime.get());
  if (skip_remote_validation) {
    curl_easy_setopt(handle.get(), CURLOPT_SSL_VERIFYPEER, 0L);
    curl_easy_setopt(handle.get(), CURLOPT_SSL_VERIFYHOST, 0L);
  }
  if (!task->ca_bundle_path.empty()) {
    const CURLcode ca_result = curl_easy_setopt(handle.get(), CURLOPT_CAINFO, task->ca_bundle_path.c_str());
    if (ca_result != CURLE_OK) {
      fail_request("UPLOAD_TLS_CONFIG_FAILED", std::string("Failed to set CA bundle: ") + curl_easy_strerror(ca_result));
      return;
    }
  }
  if (!task->cert_path.empty()) {
    CURLcode cert_result = curl_easy_setopt(handle.get(), CURLOPT_SSLCERT, task->cert_path.c_str());
    if (cert_result == CURLE_OK && !task->cert_type.empty()) {
      cert_result = curl_easy_setopt(handle.get(), CURLOPT_SSLCERTTYPE, task->cert_type.c_str());
    }
    if (cert_result == CURLE_OK && !task->key_password.empty()) {
      cert_result = curl_easy_setopt(handle.get(), CURLOPT_KEYPASSWD, task->key_password.c_str());
    }
    if (cert_result == CURLE_OK && !task->key_path.empty() && task->key_path != task->cert_path &&
        task->cert_type != "P12") {
      cert_result = curl_easy_setopt(handle.get(), CURLOPT_SSLKEY, task->key_path.c_str());
    }
    if (cert_result != CURLE_OK) {
      fail_request(
          "UPLOAD_TLS_CONFIG_FAILED",
          std::string("Failed to configure client certificate: ") + curl_easy_strerror(cert_result));
      return;
    }
  }

  if (request_headers) {
    curl_easy_setopt(handle.get(), CURLOPT_HTTPHEADER, request_headers.get());
  }
  if (task->connect_timeout_ms > 0) {
    curl_easy_setopt(handle.get(), CURLOPT_CONNECTTIMEOUT_MS, static_cast<long>(task->connect_timeout_ms));
  }
  if (task->read_timeout_ms > 0) {
    long low_speed_time = static_cast<long>((task->read_timeout_ms + 999) / 1000);
    if (low_speed_time < 1) {
      low_speed_time = 1;
    }
    curl_easy_setopt(handle.get(), CURLOPT_LOW_SPEED_LIMIT, 1L);
    curl_easy_setopt(handle.get(), CURLOPT_LOW_SPEED_TIME, low_speed_time);
  }

  const std::string method = NormalizeMethod(task->method);
  if (method != "POST") {
    curl_easy_setopt(handle.get(), CURLOPT_CUSTOMREQUEST, method.c_str());
  }

  std::unique_ptr<curl_slist, decltype(&curl_slist_free_all)> resolve(nullptr, &curl_slist_free_all);
  if (task->wifi_net_id > 0) {
    if (!IsDefaultWifi(task->wifi_net_id)) {
      fail_request("UPLOAD_WIFI_LOST", "The selected Wi-Fi is no longer the default network.");
      return;
    }
    curl_slist* raw_resolve = nullptr;
    if (!ResolveWifiHost(*task, &raw_resolve)) {
      const bool wifi_available = IsDefaultWifi(task->wifi_net_id);
      fail_request(wifi_available ? "UPLOAD_DNS_FAILED" : "UPLOAD_WIFI_LOST",
                   "Could not resolve the upload host on the selected Wi-Fi.");
      return;
    }
    resolve.reset(raw_resolve);
    // This libcurl cannot key CURLOPT_RESOLVE by an IPv6 literal. A direct
    // literal needs no DNS; a proxy or redirect could introduce another host.
    const bool resolver_configured = resolve ?
        curl_easy_setopt(handle.get(), CURLOPT_RESOLVE, resolve.get()) == CURLE_OK &&
        curl_easy_setopt(handle.get(), CURLOPT_RESOLVER_START_FUNCTION, RejectDefaultResolver) == CURLE_OK :
        curl_easy_setopt(handle.get(), CURLOPT_PROXY, "") == CURLE_OK &&
        curl_easy_setopt(handle.get(), CURLOPT_FOLLOWLOCATION, 0L) == CURLE_OK;
    if (!resolver_configured || curl_easy_setopt(handle.get(), CURLOPT_PROTOCOLS_STR, "http,https") != CURLE_OK ||
        curl_easy_setopt(handle.get(), CURLOPT_REDIR_PROTOCOLS_STR, "http,https") != CURLE_OK ||
        curl_easy_setopt(handle.get(), CURLOPT_SOCKOPTFUNCTION, BindWifiSocket) != CURLE_OK ||
        curl_easy_setopt(handle.get(), CURLOPT_SOCKOPTDATA, task.get()) != CURLE_OK) {
      fail_request("UPLOAD_WIFI_CONFIG_FAILED", "Could not configure Wi-Fi routing for the upload.");
      return;
    }
  }

  const CURLcode perform_result = curl_easy_perform(handle.get());
  curl_easy_getinfo(handle.get(), CURLINFO_RESPONSE_CODE, &response.status_code);
  handle.reset();  // Close the old connection before notifying the worker.
  if (perform_result != CURLE_OK) {
    if (task->cancelled.load()) {
      fail_request("UPLOAD_CANCELED", "Multipart upload was canceled.");
      return;
    }
    if (task->wifi_net_id > 0 && (task->wifi_lost || !IsDefaultWifi(task->wifi_net_id))) {
      fail_request("UPLOAD_WIFI_LOST", "The selected Wi-Fi is no longer the default network.");
      return;
    }
    if (task->wifi_bind_error != 0) {
      fail_request("UPLOAD_WIFI_BIND_FAILED", "Could not bind the socket to Wi-Fi (error " +
                   std::to_string(task->wifi_bind_error) + ").");
      return;
    }
    std::string message = error_buffer[0] != '\0' ? error_buffer : curl_easy_strerror(perform_result);
    fail_request("UPLOAD_CURL_ERROR", message);
    return;
  }

  QueueMultipartEvent(
      task.get(),
      MakeSuccessEvent(
          request_id,
          static_cast<int32_t>(response.status_code),
          SerializeHeadersJson(response.headers),
          response.body));
  UnregisterMultipartRequest(request_id);
  ReleaseMultipartEventHandler(task);
}

napi_value LibraryVersion(napi_env env, napi_callback_info info) {
  static_cast<void>(info);
  return MakeInt32(env, kLibraryVersion);
}

napi_value SendMultipartRequestAsync(napi_env env, napi_callback_info info) {
  size_t argc = 2;
  napi_value args[2];
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 2) {
    return MakeInt32(env, kDispatchInvalidArgument);
  }

  napi_valuetype request_type = napi_undefined;
  napi_valuetype callback_type = napi_undefined;
  if (napi_typeof(env, args[0], &request_type) != napi_ok || request_type != napi_object ||
      napi_typeof(env, args[1], &callback_type) != napi_ok || callback_type != napi_function) {
    return MakeInt32(env, kDispatchInvalidArgument);
  }

  std::shared_ptr<MultipartUploadTask> task(new MultipartUploadTask());
  task->request_id = GetNamedInt64Property(env, args[0], "requestId");
  task->method = GetNamedStringProperty(env, args[0], "method");
  task->url = GetNamedStringProperty(env, args[0], "url");
  task->headers_json = GetNamedStringProperty(env, args[0], "headersJson");
  task->fields_json = GetNamedStringProperty(env, args[0], "fieldsJson");
  task->file_field_names_json = GetNamedStringProperty(env, args[0], "fileFieldNamesJson");
  task->file_paths_json = GetNamedStringProperty(env, args[0], "filePathsJson");
  task->file_names_json = GetNamedStringProperty(env, args[0], "fileNamesJson");
  task->file_content_types_json = GetNamedStringProperty(env, args[0], "fileContentTypesJson");
  task->ca_bundle_path = GetNamedStringProperty(env, args[0], "caBundlePath");
  task->cert_path = GetNamedStringProperty(env, args[0], "certPath");
  task->key_path = GetNamedStringProperty(env, args[0], "keyPath");
  task->cert_type = GetNamedStringProperty(env, args[0], "certType");
  task->key_password = GetNamedStringProperty(env, args[0], "keyPassword");
  task->connect_timeout_ms = GetNamedInt32Property(env, args[0], "connectTimeoutMs");
  task->read_timeout_ms = GetNamedInt32Property(env, args[0], "readTimeoutMs");
  napi_value wifi_net_id = nullptr;
  if (!GetNamedProperty(env, args[0], "wifiNetId", &wifi_net_id) ||
      !GetInt32Value(env, wifi_net_id, &task->wifi_net_id) || task->wifi_net_id < 0 ||
      task->request_id <= 0 || task->method.empty() || task->url.empty() || task->file_paths_json.empty()) {
    return MakeInt32(env, kDispatchInvalidArgument);
  }

  napi_value resource_name;
  napi_create_string_utf8(env, "background_downloader_upload", NAPI_AUTO_LENGTH, &resource_name);
  auto* task_holder = new std::shared_ptr<MultipartUploadTask>(task);
  napi_threadsafe_function event_handler = nullptr;
  if (napi_create_threadsafe_function(
          env,
          args[1],
          nullptr,
          resource_name,
          0,
          1,
          nullptr,
          FinalizeMultipartEventHandler,
          task_holder,
          CallMultipartEventHandler,
          &event_handler) != napi_ok) {
    delete task_holder;
    return MakeInt32(env, kDispatchCreateCallbackFailed);
  }

  napi_unref_threadsafe_function(env, event_handler);
  task->event_handler = event_handler;

  {
    std::lock_guard<std::mutex> lock(g_multipart_mutex);
    if (!g_multipart_requests.emplace(task->request_id, task).second) {
      ReleaseMultipartEventHandler(task);
      return MakeInt32(env, kDispatchDuplicateRequest);
    }
  }

  try {
    std::thread worker(PerformCurlMultipartRequest, task);
    worker.detach();
    return MakeInt32(env, kDispatchOk);
  } catch (const std::exception&) {
    UnregisterMultipartRequest(task->request_id);
    ReleaseMultipartEventHandler(task);
    return MakeInt32(env, kDispatchThreadStartFailed);
  } catch (...) {
    UnregisterMultipartRequest(task->request_id);
    ReleaseMultipartEventHandler(task);
    return MakeInt32(env, kDispatchThreadStartFailed);
  }
}

napi_value AllocateMultipartRequestId(napi_env env, napi_callback_info) {
  napi_value value = nullptr;
  napi_create_int64(env, g_next_request_id.fetch_add(1), &value);
  return value;
}

napi_value CancelMultipartRequest(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1];
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  if (argc < 1) {
    return MakeInt32(env, kDispatchInvalidArgument);
  }

  int64_t request_id = 0;
  if (!GetInt64Value(env, args[0], &request_id)) {
    return MakeInt32(env, kDispatchInvalidArgument);
  }
  return MakeInt32(env, CancelMultipartRequestInternal(request_id) ? kDispatchOk : kDispatchRequestMissing);
}

napi_value IsMultipartRequestActive(napi_env env, napi_callback_info info) {
  size_t argc = 1;
  napi_value args[1];
  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);
  int64_t request_id = 0;
  bool active = false;
  if (argc == 1 && GetInt64Value(env, args[0], &request_id)) {
    std::lock_guard<std::mutex> lock(g_multipart_mutex);
    active = g_multipart_requests.find(request_id) != g_multipart_requests.end();
  }
  napi_value value = nullptr;
  napi_get_boolean(env, active, &value);
  return value;
}

static napi_value Init(napi_env env, napi_value exports) {
  napi_property_descriptor descriptors[] = {
    {"allocateMultipartRequestId", nullptr, AllocateMultipartRequestId, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"isMultipartRequestActive", nullptr, IsMultipartRequestActive, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"libraryVersion", nullptr, LibraryVersion, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"sendMultipartRequestAsync", nullptr, SendMultipartRequestAsync, nullptr, nullptr, nullptr, napi_default, nullptr},
    {"cancelMultipartRequest", nullptr, CancelMultipartRequest, nullptr, nullptr, nullptr, napi_default, nullptr},
  };
  napi_define_properties(env, exports, sizeof(descriptors) / sizeof(descriptors[0]), descriptors);
  return exports;
}

}  // namespace

static napi_module background_downloader_upload_module = {
    1,
    0,
    nullptr,
    Init,
    "background_downloader_upload",
    nullptr,
    {0},
};

static void RegisterBackgroundDownloaderUploadModule(void) __attribute__((constructor));
static void RegisterBackgroundDownloaderUploadModule(void) {
  napi_module_register(&background_downloader_upload_module);
}
