#include "gatt_connection_manager.h"

#include <winrt/Windows.Devices.Bluetooth.Advertisement.h>

#include <array>
#include <optional>
#include <sstream>
#include <utility>

namespace flutter_ble_central {

using namespace winrt;
using namespace winrt::Windows::Foundation;
using namespace winrt::Windows::Foundation::Collections;
using namespace winrt::Windows::Storage::Streams;
using namespace winrt::Windows::Devices::Bluetooth;
using namespace winrt::Windows::Devices::Bluetooth::GenericAttributeProfile;
using namespace winrt::Windows::Devices::Enumeration;

using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;

namespace {

// The tail of the Bluetooth Base UUID, onto which the 16 and 32 bit short forms
// of a uuid are expanded.
constexpr auto kBluetoothBaseSuffix = "00001000800000805F9B34FB";

uint8_t ParseHexDigit(char digit, const std::string& uuid) {
  if (digit >= '0' && digit <= '9') return static_cast<uint8_t>(digit - '0');
  if (digit >= 'a' && digit <= 'f') return static_cast<uint8_t>(digit - 'a' + 10);
  if (digit >= 'A' && digit <= 'F') return static_cast<uint8_t>(digit - 'A' + 10);
  throw InvalidArgument("Invalid uuid: " + uuid);
}

std::vector<uint8_t> ToBytes(IBuffer const& buffer) {
  if (!buffer) return {};
  auto reader = DataReader::FromBuffer(buffer);
  std::vector<uint8_t> bytes(reader.UnconsumedBufferLength());
  reader.ReadBytes(bytes);
  return bytes;
}

IBuffer ToBuffer(const std::vector<uint8_t>& bytes) {
  DataWriter writer;
  writer.WriteBytes(bytes);
  return writer.DetachBuffer();
}

EncodableValue ToEncodableBytes(const std::vector<uint8_t>& bytes) {
  // Dart reads this back as a list of ints rather than a byte buffer, matching
  // what the Android implementation sends.
  EncodableList list;
  list.reserve(bytes.size());
  for (auto byte : bytes) list.push_back(EncodableValue(static_cast<int>(byte)));
  return EncodableValue(list);
}

// Keys a characteristic within a connection.
std::string CharacteristicKey(const winrt::guid& service_uuid,
                              const winrt::guid& characteristic_uuid) {
  return FormatUuid(service_uuid) + "/" + FormatUuid(characteristic_uuid);
}

// The message a GATT status that is not Success deserves.
std::string DescribeStatus(GattCommunicationStatus status) {
  switch (status) {
    case GattCommunicationStatus::Unreachable:
      return "The peripheral is unreachable";
    case GattCommunicationStatus::ProtocolError:
      return "The peripheral answered with a protocol error";
    case GattCommunicationStatus::AccessDenied:
      return "Access denied; the peripheral may need to be paired first";
    default:
      return "The operation failed";
  }
}

// Answers a failure from the UI thread. A handler may run on the thread pool
// and cannot co_await, so it hands the reply here; it is dropped if the manager
// has gone by then.
winrt::fire_and_forget ReplyError(std::shared_ptr<std::atomic_bool> lifetime,
                                  winrt::apartment_context ui_thread,
                                  MethodResult result, std::string code,
                                  std::string message) {
  try {
    co_await ui_thread;
    if (!lifetime->load()) co_return;
    result->Error(code, message);
  } catch (...) {
    // An exception leaving here would take the process with it.
  }
}

}  // namespace

winrt::guid ParseUuid(const std::string& value) {
  std::string hex;
  for (char character : value) {
    if (character != '-') hex.push_back(character);
  }

  switch (hex.size()) {
    case 4: hex = "0000" + hex + kBluetoothBaseSuffix; break;
    case 8: hex = hex + kBluetoothBaseSuffix; break;
    case 32: break;
    default: throw InvalidArgument("Invalid uuid: " + value);
  }

  std::array<uint8_t, 16> bytes{};
  for (size_t i = 0; i < bytes.size(); i++) {
    bytes[i] = static_cast<uint8_t>((ParseHexDigit(hex[i * 2], value) << 4) |
                                    ParseHexDigit(hex[i * 2 + 1], value));
  }

  return winrt::guid{
      (static_cast<uint32_t>(bytes[0]) << 24) |
          (static_cast<uint32_t>(bytes[1]) << 16) |
          (static_cast<uint32_t>(bytes[2]) << 8) | static_cast<uint32_t>(bytes[3]),
      static_cast<uint16_t>((static_cast<uint16_t>(bytes[4]) << 8) | bytes[5]),
      static_cast<uint16_t>((static_cast<uint16_t>(bytes[6]) << 8) | bytes[7]),
      {bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14],
       bytes[15]},
  };
}

std::string FormatUuid(const winrt::guid& value) {
  static const char* digits = "0123456789abcdef";
  std::string out;
  out.reserve(36);

  auto append = [&out](uint8_t byte) {
    out.push_back(digits[(byte >> 4) & 0x0F]);
    out.push_back(digits[byte & 0x0F]);
  };

  append(static_cast<uint8_t>(value.Data1 >> 24));
  append(static_cast<uint8_t>(value.Data1 >> 16));
  append(static_cast<uint8_t>(value.Data1 >> 8));
  append(static_cast<uint8_t>(value.Data1));
  out.push_back('-');
  append(static_cast<uint8_t>(value.Data2 >> 8));
  append(static_cast<uint8_t>(value.Data2));
  out.push_back('-');
  append(static_cast<uint8_t>(value.Data3 >> 8));
  append(static_cast<uint8_t>(value.Data3));
  out.push_back('-');
  append(value.Data4[0]);
  append(value.Data4[1]);
  out.push_back('-');
  for (size_t i = 2; i < 8; i++) append(value.Data4[i]);

  return out;
}

GattConnectionManager::GattConnectionManager(
    std::shared_ptr<std::atomic_bool> alive, winrt::apartment_context ui_thread)
    : alive_(std::move(alive)), ui_thread_(std::move(ui_thread)) {}

GattConnectionManager::~GattConnectionManager() { CloseAll(); }

void GattConnectionManager::SetCallbacks(StateCallback on_state,
                                         ValueCallback on_value,
                                         BondCallback on_bond,
                                         MtuCallback on_mtu) {
  on_state_ = std::move(on_state);
  on_value_ = std::move(on_value);
  on_bond_ = std::move(on_bond);
  on_mtu_ = std::move(on_mtu);
}

GattConnectionManager::Connection* GattConnectionManager::Find(
    const std::string& key) {
  auto it = connections_.find(key);
  return it == connections_.end() ? nullptr : &it->second;
}

const GattConnectionManager::Connection* GattConnectionManager::Find(
    const std::string& key) const {
  auto it = connections_.find(key);
  return it == connections_.end() ? nullptr : &it->second;
}

bool GattConnectionManager::FindCharacteristic(
    const std::string& key, const winrt::guid& service_uuid,
    const winrt::guid& characteristic_uuid, GattCharacteristic& characteristic,
    std::string& error) const {
  const auto* connection = Find(key);
  if (!connection) {
    error = "Device not connected";
    return false;
  }
  auto it = connection->characteristics.find(
      CharacteristicKey(service_uuid, characteristic_uuid));
  if (it == connection->characteristics.end()) {
    error =
        "Characteristic not found; call discoverServices before reading or "
        "writing";
    return false;
  }
  characteristic = it->second;
  return true;
}

void GattConnectionManager::PublishState(const std::string& key,
                                         ConnectionState state) {
  auto* connection = Find(key);
  if (connection) {
    if (connection->state == state) return;
    connection->state = state;
  }
  if (on_state_) on_state_(key, state);
}

void GattConnectionManager::Close(const std::string& key) {
  auto it = connections_.find(key);
  if (it == connections_.end()) return;
  auto& connection = it->second;

  // Revoke before releasing: an event arriving afterwards would run against a
  // connection that is already gone.
  try {
    for (auto& [_, subscription] : connection.subscriptions) {
      subscription.characteristic.ValueChanged(subscription.token);
    }
    if (connection.device && connection.connection_status_token) {
      connection.device.ConnectionStatusChanged(connection.connection_status_token);
    }
    if (connection.session && connection.max_pdu_size_token) {
      connection.session.MaxPduSizeChanged(connection.max_pdu_size_token);
    }
    if (connection.session) {
      connection.session.MaintainConnection(false);
      connection.session.Close();
    }
#if defined(NTDDI_WIN10_CO)
    // After the handlers are revoked, and on its own: a failure here must not
    // skip the rest.
    if (connection.connection_parameters) {
      try {
        connection.connection_parameters.Close();
      } catch (...) {
      }
    }
#endif
    for (auto& service : connection.services) {
      service.Close();
    }
    if (connection.device) {
      connection.device.Close();
    }
  } catch (...) {
    // Already gone, or the radio went away underneath it.
  }

  connections_.erase(it);
}

void GattConnectionManager::CloseAll() {
  std::vector<std::string> keys;
  keys.reserve(connections_.size());
  for (const auto& [key, _] : connections_) keys.push_back(key);
  for (const auto& key : keys) Close(key);
}

ConnectionState GattConnectionManager::GetConnectionState(
    uint64_t address) const {
  const auto* connection = Find(std::to_string(address));
  if (!connection) return ConnectionState::Disconnected;
  if (connection->pending) return ConnectionState::Connecting;
  try {
    return connection->device && connection->device.ConnectionStatus() ==
                                     BluetoothConnectionStatus::Connected
               ? ConnectionState::Connected
               : connection->state;
  } catch (...) {
    return ConnectionState::Disconnected;
  }
}

winrt::fire_and_forget GattConnectionManager::OnConnectionStatusChanged(
    BluetoothLEDevice sender, std::shared_ptr<std::atomic_bool> lifetime,
    winrt::apartment_context ui_thread) {
  auto connected = false;
  std::string key;
  try {
    connected = sender.ConnectionStatus() == BluetoothConnectionStatus::Connected;
    key = std::to_string(sender.BluetoothAddress());
  } catch (...) {
    co_return;
  }

  try {
    co_await ui_thread;
    if (!lifetime->load()) co_return;
    if (!Find(key)) co_return;
    PublishState(key, connected ? ConnectionState::Connected
                                : ConnectionState::Disconnected);
  } catch (...) {
    // An exception leaving here would take the process with it.
  }
}

winrt::fire_and_forget GattConnectionManager::Connect(uint64_t address,
                                                      MethodResult result) {
  auto lifetime = alive_;
  auto ui_thread = ui_thread_;
  auto key = std::to_string(address);
  // The entry this call made, so the failure path tears down only that one,
  // and whether Dart has its answer already.
  uint32_t token = 0;
  auto answered = false;
  std::optional<std::string> failure;

  try {
    if (auto* existing = Find(key)) {
      auto linked = false;
      try {
        linked = existing->device && existing->device.ConnectionStatus() ==
                                         BluetoothConnectionStatus::Connected;
      } catch (...) {
      }
      if (linked) {
        result->Error("CONNECTION_ERROR", "Already connected to device");
        co_return;
      }
      auto connecting = existing->pending || existing->state == ConnectionState::Connecting;
      if (connecting) {
        result->Error("CONNECTION_ERROR", "Already connecting to device");
        co_return;
      }
      // The link dropped and left the entry behind; start again from scratch.
      // The drop may not have reached Dart yet, so it is reported first.
      if (existing->state != ConnectionState::Disconnected) {
        PublishState(key, ConnectionState::Disconnected);
      }
      Close(key);
    }

    // Recorded before the first wait, so a disconnect in the meantime has an
    // attempt to cancel, and getConnectionState can see it.
    token = ++next_token_;
    connections_[key].token = token;
    connections_[key].pending = true;
    auto cancelled = [this, &key, token] {
      auto* connection = Find(key);
      return !connection || connection->token != token;
    };

    // Windows has no explicit connect. Resolving the device and holding a
    // session open with MaintainConnection is what brings the link up, and the
    // radio reports it through ConnectionStatusChanged.
    //
    // A random address Windows has not connected to before only resolves while
    // the radio is hearing it advertise, and a caller has usually stopped its
    // scan by now, as soon as it found the peripheral. Until the address
    // resolves, a scan of this call's own keeps it heard.
    struct Lookup {
      Windows::Devices::Bluetooth::Advertisement::BluetoothLEAdvertisementWatcher
          watcher{nullptr};
      void Stop() {
        try {
          if (watcher) watcher.Stop();
        } catch (...) {
        }
        watcher = nullptr;
      }
      ~Lookup() { Stop(); }
    } lookup;
    BluetoothLEDevice device{nullptr};
    for (int attempt = 1;; ++attempt) {
      device = co_await BluetoothLEDevice::FromBluetoothAddressAsync(address);
      co_await ui_thread;
      if (!lifetime->load()) co_return;
      if (device || cancelled() || attempt == 10) break;
      if (!lookup.watcher) {
        try {
          lookup.watcher = Windows::Devices::Bluetooth::Advertisement::
              BluetoothLEAdvertisementWatcher();
          lookup.watcher.ScanningMode(Windows::Devices::Bluetooth::Advertisement::
                                          BluetoothLEScanningMode::Active);
          // Windows will not start a watcher nobody listens to; what it hears
          // matters only to the radio.
          lookup.watcher.Received([](auto&&, auto&&) {});
          lookup.watcher.Start();
        } catch (...) {
          lookup.Stop();
          break;
        }
      }
      // Stopped by the radio, which is off or refused the scan: nothing will
      // be heard, so waiting longer cannot help.
      if (lookup.watcher.Status() == Windows::Devices::Bluetooth::Advertisement::
                                         BluetoothLEAdvertisementWatcherStatus::Aborted) {
        break;
      }
      co_await winrt::resume_after(std::chrono::seconds(1));
      co_await ui_thread;
      if (!lifetime->load()) co_return;
    }
    lookup.Stop();

    if (cancelled()) {
      if (device) device.Close();
      result->Error("CONNECTION_ERROR", "Disconnected before the connection was made");
      co_return;
    }
    if (!device) {
      connections_.erase(key);
      result->Error("CONNECTION_ERROR",
                    "No peripheral with that address is in range");
      co_return;
    }

    auto session = co_await GattSession::FromDeviceIdAsync(device.BluetoothDeviceId());
    co_await ui_thread;
    if (!lifetime->load()) co_return;

    // Cancelled while the session opened; it is dropped rather than left
    // holding the link.
    if (cancelled()) {
      session.Close();
      device.Close();
      result->Error("CONNECTION_ERROR", "Disconnected before the connection was made");
      co_return;
    }

    auto& connection = *Find(key);
    connection.pending = false;
    connection.device = device;
    connection.session = session;

    // Windows negotiates the MTU on its own after the link comes up; this is
    // the only way to hear about it. Subscribed before the link is asked for,
    // so the negotiation cannot slip past.
    connection.max_pdu_size_token = session.MaxPduSizeChanged(
        [this, lifetime, ui_thread, key](GattSession const& sender,
                              winrt::Windows::Foundation::IInspectable const&) {
          if (!lifetime->load()) return;
          PublishMtu(lifetime, ui_thread, key,
                     static_cast<int>(sender.MaxPduSize()));
        });
    // Handed the lifetime flag and the apartment rather than reading them off
    // `this`, which may be gone by the time an event arrives.
    connection.connection_status_token = device.ConnectionStatusChanged(
        [this, lifetime, ui_thread](BluetoothLEDevice const& sender,
                                    IInspectable const&) {
          if (!lifetime->load()) return;
          OnConnectionStatusChanged(sender, lifetime, ui_thread);
        });
    // MaintainConnection is what brings the link up; it does not do so at once,
    // and the radio reports the result through ConnectionStatusChanged.
    session.MaintainConnection(true);
    // A link another app already holds has negotiated before this one saw it.
    auto negotiated = static_cast<int>(session.MaxPduSize());
    connection.mtu_settled = negotiated > 23;
    if (negotiated > 23) PublishMtu(lifetime, ui_thread, key, negotiated);

    answered = true;
    result->Success();

    // Report where the link already is. A peripheral another app is talking to
    // is connected the moment it resolves, and ConnectionStatusChanged will
    // never fire to say so.
    auto connected =
        device.ConnectionStatus() == BluetoothConnectionStatus::Connected;
    PublishState(key, connected ? ConnectionState::Connected
                                : ConnectionState::Connecting);
    if (connected) co_return;

    // MaintainConnection on its own only says the link should be kept once it
    // exists; the radio does not reach out until something asks the peripheral
    // for its database. Without this a connect to an unpaired peripheral sits
    // in connecting until it times out, and the peripheral never sees it.
    co_await device.GetGattServicesAsync(BluetoothCacheMode::Uncached);
    co_await ui_thread;
    if (!lifetime->load()) co_return;

    // Closed, or reconnected under the same address, while the request was out.
    if (cancelled()) co_return;

    // ConnectionStatusChanged reports the link coming up, but it has often
    // already fired by the time the request resolves.
    if (device.ConnectionStatus() == BluetoothConnectionStatus::Connected) {
      PublishState(key, ConnectionState::Connected);
    }
    co_return;
  } catch (const winrt::hresult_error& error) {
    failure = winrt::to_string(error.message());
  } catch (...) {
    failure = "Failed to connect";
  }
  if (!failure) co_return;

  try {
    // The exception may have surfaced on the thread pool. The apartment is a
    // copy, since teardown may have run while this call waited.
    co_await ui_thread;
    if (!lifetime->load()) co_return;

    // A disconnect and a new connect may have replaced this call's entry while
    // it waited on the peripheral; that one is not this call's to tear down.
    auto* connection = Find(key);
    auto ours = token != 0 && connection && connection->token == token;
    if (ours) Close(key);
    if (!answered) {
      result->Error("CONNECTION_ERROR", *failure);
    } else if (ours && on_state_) {
      // Dart already has its answer, so the failure goes out as a state.
      on_state_(key, ConnectionState::Disconnected);
    }
  } catch (...) {
    // An exception leaving here would take the process with it.
  }
}

winrt::fire_and_forget GattConnectionManager::Disconnect(uint64_t address,
                                                         MethodResult result) {
  auto key = std::to_string(address);
  try {
    if (!Find(key)) {
      result->Error("CONNECTION_ERROR", "Device not connected");
      co_return;
    }
    Close(key);
    if (on_state_) on_state_(key, ConnectionState::Disconnected);
    result->Success();
  } catch (...) {
    result->Error("CONNECTION_ERROR", "Failed to disconnect");
  }
}

winrt::fire_and_forget GattConnectionManager::DiscoverServices(
    uint64_t address, MethodResult result) {
  auto lifetime = alive_;
  auto ui_thread = ui_thread_;
  auto key = std::to_string(address);

  try {
    auto* connection = Find(key);
    if (!connection || !connection->device) {
      result->Error("SERVICE_DISCOVERY_ERROR", "Device not connected");
      co_return;
    }
    auto device = connection->device;
    auto token = connection->token;

    // Uncached, so a peripheral whose database changed since Windows last saw
    // it is read again rather than answered from the pairing store.
    auto services_result =
        co_await device.GetGattServicesAsync(BluetoothCacheMode::Uncached);
    co_await ui_thread;
    if (!lifetime->load()) co_return;

    if (services_result.Status() != GattCommunicationStatus::Success) {
      result->Error("SERVICE_DISCOVERY_ERROR",
                    DescribeStatus(services_result.Status()));
      co_return;
    }

    std::vector<GattDeviceService> services;
    std::map<std::string, GattCharacteristic> characteristics;
    EncodableList serialized;

    for (auto const& service : services_result.Services()) {
      auto service_uuid = FormatUuid(service.Uuid());

      auto characteristics_result =
          co_await service.GetCharacteristicsAsync(BluetoothCacheMode::Uncached);
      co_await ui_thread;
      if (!lifetime->load()) co_return;

      // A service that refuses to be read is reported without its
      // characteristics rather than failing the whole discovery.
      EncodableList serialized_characteristics;
      if (characteristics_result.Status() == GattCommunicationStatus::Success) {
        for (auto const& characteristic : characteristics_result.Characteristics()) {
          auto characteristic_uuid = FormatUuid(characteristic.Uuid());
          auto properties = characteristic.CharacteristicProperties();
          auto has = [&properties](GattCharacteristicProperties flag) {
            return (properties & flag) != GattCharacteristicProperties::None;
          };

          EncodableList serialized_descriptors;
          auto descriptors_result = co_await characteristic.GetDescriptorsAsync(
              BluetoothCacheMode::Uncached);
          co_await ui_thread;
          if (!lifetime->load()) co_return;

          if (descriptors_result.Status() == GattCommunicationStatus::Success) {
            for (auto const& descriptor : descriptors_result.Descriptors()) {
              serialized_descriptors.push_back(EncodableValue(EncodableMap{
                  {EncodableValue("uuid"), EncodableValue(FormatUuid(descriptor.Uuid()))},
                  {EncodableValue("characteristicUuid"), EncodableValue(characteristic_uuid)},
                  {EncodableValue("serviceUuid"), EncodableValue(service_uuid)},
              }));
            }
          }

          serialized_characteristics.push_back(EncodableValue(EncodableMap{
              {EncodableValue("uuid"), EncodableValue(characteristic_uuid)},
              {EncodableValue("serviceUuid"), EncodableValue(service_uuid)},
              {EncodableValue("properties"),
               EncodableValue(EncodableMap{
                   {EncodableValue("broadcast"),
                    EncodableValue(has(GattCharacteristicProperties::Broadcast))},
                   {EncodableValue("read"),
                    EncodableValue(has(GattCharacteristicProperties::Read))},
                   {EncodableValue("writeWithoutResponse"),
                    EncodableValue(has(GattCharacteristicProperties::WriteWithoutResponse))},
                   {EncodableValue("write"),
                    EncodableValue(has(GattCharacteristicProperties::Write))},
                   {EncodableValue("notify"),
                    EncodableValue(has(GattCharacteristicProperties::Notify))},
                   {EncodableValue("indicate"),
                    EncodableValue(has(GattCharacteristicProperties::Indicate))},
                   {EncodableValue("authenticatedSignedWrites"),
                    EncodableValue(has(GattCharacteristicProperties::AuthenticatedSignedWrites))},
                   {EncodableValue("extendedProperties"),
                    EncodableValue(has(GattCharacteristicProperties::ExtendedProperties))},
               })},
              {EncodableValue("descriptors"), EncodableValue(serialized_descriptors)},
          }));

          characteristics.emplace(
              CharacteristicKey(service.Uuid(), characteristic.Uuid()),
              characteristic);
        }
      }

      services.push_back(service);
      serialized.push_back(EncodableValue(EncodableMap{
          {EncodableValue("uuid"), EncodableValue(service_uuid)},
          // Windows only hands back primary services.
          {EncodableValue("isPrimary"), EncodableValue(true)},
          {EncodableValue("characteristics"), EncodableValue(serialized_characteristics)},
      }));
    }

    // A disconnect, or a reconnect, while this was in flight. What it left
    // behind is not this call's to overwrite.
    auto* current = Find(key);
    if (!current || current->token != token) {
      result->Error("SERVICE_DISCOVERY_ERROR",
                    "Disconnected before discovery finished");
      co_return;
    }

    // The peripheral keeps notifying across a rediscovery, but Windows only
    // delivers to handlers on the objects it just handed out, so each
    // subscription moves over to its new characteristic.
    auto& subscriptions = current->subscriptions;
    for (auto it = subscriptions.begin(); it != subscriptions.end();) {
      try {
        it->second.characteristic.ValueChanged(it->second.token);
      } catch (...) {
      }
      auto found = characteristics.find(it->first);
      if (found == characteristics.end()) {
        it = subscriptions.erase(it);
        continue;
      }
      try {
        it->second = {found->second, Subscribe(key, it->first, found->second)};
        ++it;
      } catch (...) {
        it = subscriptions.erase(it);
      }
    }

    current->services = std::move(services);
    current->characteristics = std::move(characteristics);
    result->Success(EncodableValue(serialized));
  } catch (const winrt::hresult_error& error) {
    ReplyError(lifetime, ui_thread, std::move(result), "SERVICE_DISCOVERY_ERROR",
               winrt::to_string(error.message()));
  } catch (...) {
    ReplyError(lifetime, ui_thread, std::move(result), "SERVICE_DISCOVERY_ERROR",
               "Failed to discover services");
  }
}

winrt::fire_and_forget GattConnectionManager::ReadCharacteristic(
    uint64_t address, winrt::guid service_uuid, winrt::guid characteristic_uuid,
    MethodResult result) {
  auto lifetime = alive_;
  auto ui_thread = ui_thread_;
  auto key = std::to_string(address);

  try {
    GattCharacteristic characteristic{nullptr};
    std::string error;
    if (!FindCharacteristic(key, service_uuid, characteristic_uuid, characteristic,
                            error)) {
      result->Error("READ_ERROR", error);
      co_return;
    }
    if ((characteristic.CharacteristicProperties() &
         GattCharacteristicProperties::Read) ==
        GattCharacteristicProperties::None) {
      result->Error("READ_ERROR", "Characteristic does not support read");
      co_return;
    }

    auto read = co_await characteristic.ReadValueAsync(BluetoothCacheMode::Uncached);
    auto bytes = read.Status() == GattCommunicationStatus::Success
                     ? ToBytes(read.Value())
                     : std::vector<uint8_t>{};
    auto status = read.Status();

    co_await ui_thread;
    if (!lifetime->load()) co_return;

    if (status != GattCommunicationStatus::Success) {
      result->Error("READ_ERROR", DescribeStatus(status));
      co_return;
    }
    result->Success(ToEncodableBytes(bytes));
  } catch (const winrt::hresult_error& error) {
    ReplyError(lifetime, ui_thread, std::move(result), "READ_ERROR",
               winrt::to_string(error.message()));
  } catch (...) {
    ReplyError(lifetime, ui_thread, std::move(result), "READ_ERROR",
               "Failed to read the characteristic");
  }
}

winrt::fire_and_forget GattConnectionManager::WriteCharacteristic(
    uint64_t address, winrt::guid service_uuid, winrt::guid characteristic_uuid,
    std::vector<uint8_t> value, bool without_response, MethodResult result) {
  auto lifetime = alive_;
  auto ui_thread = ui_thread_;
  auto key = std::to_string(address);

  try {
    GattCharacteristic characteristic{nullptr};
    std::string error;
    if (!FindCharacteristic(key, service_uuid, characteristic_uuid, characteristic,
                            error)) {
      result->Error("WRITE_ERROR", error);
      co_return;
    }

    auto option = without_response ? GattWriteOption::WriteWithoutResponse
                                   : GattWriteOption::WriteWithResponse;
    auto required = without_response
                        ? GattCharacteristicProperties::WriteWithoutResponse
                        : GattCharacteristicProperties::Write;
    if ((characteristic.CharacteristicProperties() & required) ==
        GattCharacteristicProperties::None) {
      result->Error("WRITE_ERROR",
                    without_response
                        ? "Characteristic does not support write without response"
                        : "Characteristic does not support write");
      co_return;
    }

    auto write =
        co_await characteristic.WriteValueWithResultAsync(ToBuffer(value), option);
    auto status = write.Status();

    co_await ui_thread;
    if (!lifetime->load()) co_return;

    if (status != GattCommunicationStatus::Success) {
      result->Error("WRITE_ERROR", DescribeStatus(status));
      co_return;
    }
    result->Success();
  } catch (const winrt::hresult_error& error) {
    ReplyError(lifetime, ui_thread, std::move(result), "WRITE_ERROR",
               winrt::to_string(error.message()));
  } catch (...) {
    ReplyError(lifetime, ui_thread, std::move(result), "WRITE_ERROR",
               "Failed to write the characteristic");
  }
}

winrt::fire_and_forget GattConnectionManager::SetCharacteristicNotification(
    uint64_t address, winrt::guid service_uuid, winrt::guid characteristic_uuid,
    bool enable, MethodResult result) {
  auto lifetime = alive_;
  auto ui_thread = ui_thread_;
  auto key = std::to_string(address);
  auto characteristic_key = CharacteristicKey(service_uuid, characteristic_uuid);

  try {
    GattCharacteristic characteristic{nullptr};
    std::string error;
    if (!FindCharacteristic(key, service_uuid, characteristic_uuid, characteristic,
                            error)) {
      result->Error("NOTIFICATION_ERROR", error);
      co_return;
    }

    auto properties = characteristic.CharacteristicProperties();
    auto descriptor_value =
        GattClientCharacteristicConfigurationDescriptorValue::None;
    if (enable) {
      if ((properties & GattCharacteristicProperties::Notify) !=
          GattCharacteristicProperties::None) {
        descriptor_value =
            GattClientCharacteristicConfigurationDescriptorValue::Notify;
      } else if ((properties & GattCharacteristicProperties::Indicate) !=
                 GattCharacteristicProperties::None) {
        descriptor_value =
            GattClientCharacteristicConfigurationDescriptorValue::Indicate;
      } else {
        result->Error("NOTIFICATION_ERROR",
                      "Characteristic supports neither notify nor indicate");
        co_return;
      }
    }

    auto written =
        co_await characteristic
            .WriteClientCharacteristicConfigurationDescriptorWithResultAsync(
                descriptor_value);
    auto status = written.Status();

    co_await ui_thread;
    if (!lifetime->load()) co_return;

    if (status != GattCommunicationStatus::Success) {
      result->Error("NOTIFICATION_ERROR", DescribeStatus(status));
      co_return;
    }

    auto* connection = Find(key);
    if (!connection) {
      result->Error("NOTIFICATION_ERROR", "Device not connected");
      co_return;
    }

    auto existing = connection->subscriptions.find(characteristic_key);
    if (enable) {
      if (existing == connection->subscriptions.end()) {
        // A discovery that finished during the write replaced the object.
        auto cached = connection->characteristics.find(characteristic_key);
        if (cached != connection->characteristics.end()) {
          characteristic = cached->second;
        }
        connection->subscriptions[characteristic_key] = {
            characteristic, Subscribe(key, characteristic_key, characteristic)};
      }
    } else if (existing != connection->subscriptions.end()) {
      existing->second.characteristic.ValueChanged(existing->second.token);
      connection->subscriptions.erase(existing);
    }

    result->Success();
  } catch (const winrt::hresult_error& error) {
    ReplyError(lifetime, ui_thread, std::move(result), "NOTIFICATION_ERROR",
               winrt::to_string(error.message()));
  } catch (...) {
    ReplyError(lifetime, ui_thread, std::move(result), "NOTIFICATION_ERROR",
               "Failed to change the notification");
  }
}

winrt::event_token GattConnectionManager::Subscribe(
    const std::string& key, const std::string& characteristic_key,
    GattCharacteristic const& characteristic) {
  auto lifetime = alive_;
  auto ui_thread = ui_thread_;
  auto separator = characteristic_key.find('/');
  auto service_uuid = characteristic_key.substr(0, separator);
  auto characteristic_uuid = characteristic_key.substr(separator + 1);
  // The lifetime flag is captured rather than read off `this`, so that a
  // notification still on the thread pool after teardown returns without
  // touching the manager at all.
  return characteristic.ValueChanged(
      [this, lifetime, ui_thread, key, service_uuid, characteristic_uuid](
          GattCharacteristic const&, GattValueChangedEventArgs const& args) {
        if (!lifetime->load()) return;
        PublishValue(lifetime, ui_thread, key, service_uuid, characteristic_uuid,
                     ToBytes(args.CharacteristicValue()));
      });
}

winrt::fire_and_forget GattConnectionManager::PublishValue(
    std::shared_ptr<std::atomic_bool> lifetime,
    winrt::apartment_context ui_thread, std::string address,
    std::string service_uuid, std::string characteristic_uuid,
    std::vector<uint8_t> value) {
  try {
    co_await ui_thread;
    if (!lifetime->load()) co_return;
    if (on_value_) on_value_(address, service_uuid, characteristic_uuid, value);
  } catch (...) {
    // An exception leaving here would take the process with it.
  }
}

winrt::fire_and_forget GattConnectionManager::PublishMtu(
    std::shared_ptr<std::atomic_bool> lifetime,
    winrt::apartment_context ui_thread, std::string address, int mtu) {
  try {
    co_await ui_thread;
    if (!lifetime->load()) co_return;
    if (auto* connection = Find(address)) connection->mtu_settled = true;
    if (on_mtu_) on_mtu_(address, mtu);
  } catch (...) {
    // An exception leaving here would take the process with it.
  }
}

winrt::fire_and_forget GattConnectionManager::ReadDescriptor(
    uint64_t address, winrt::guid service_uuid, winrt::guid characteristic_uuid,
    winrt::guid descriptor_uuid, MethodResult result) {
  auto lifetime = alive_;
  auto ui_thread = ui_thread_;
  auto key = std::to_string(address);

  try {
    GattCharacteristic characteristic{nullptr};
    std::string error;
    if (!FindCharacteristic(key, service_uuid, characteristic_uuid, characteristic,
                            error)) {
      result->Error("READ_DESCRIPTOR_ERROR", error);
      co_return;
    }

    auto descriptors = co_await characteristic.GetDescriptorsForUuidAsync(
        descriptor_uuid, BluetoothCacheMode::Uncached);
    co_await ui_thread;
    if (!lifetime->load()) co_return;

    if (descriptors.Status() != GattCommunicationStatus::Success ||
        descriptors.Descriptors().Size() == 0) {
      result->Error("READ_DESCRIPTOR_ERROR", "Descriptor not found");
      co_return;
    }

    auto read = co_await descriptors.Descriptors().GetAt(0).ReadValueAsync(
        BluetoothCacheMode::Uncached);
    auto status = read.Status();
    auto bytes = status == GattCommunicationStatus::Success
                     ? ToBytes(read.Value())
                     : std::vector<uint8_t>{};

    co_await ui_thread;
    if (!lifetime->load()) co_return;

    if (status != GattCommunicationStatus::Success) {
      result->Error("READ_DESCRIPTOR_ERROR", DescribeStatus(status));
      co_return;
    }
    result->Success(ToEncodableBytes(bytes));
  } catch (const winrt::hresult_error& error) {
    ReplyError(lifetime, ui_thread, std::move(result), "READ_DESCRIPTOR_ERROR",
               winrt::to_string(error.message()));
  } catch (...) {
    ReplyError(lifetime, ui_thread, std::move(result), "READ_DESCRIPTOR_ERROR",
               "Failed to read the descriptor");
  }
}

winrt::fire_and_forget GattConnectionManager::WriteDescriptor(
    uint64_t address, winrt::guid service_uuid, winrt::guid characteristic_uuid,
    winrt::guid descriptor_uuid, std::vector<uint8_t> value,
    MethodResult result) {
  auto lifetime = alive_;
  auto ui_thread = ui_thread_;
  auto key = std::to_string(address);

  try {
    GattCharacteristic characteristic{nullptr};
    std::string error;
    if (!FindCharacteristic(key, service_uuid, characteristic_uuid, characteristic,
                            error)) {
      result->Error("WRITE_DESCRIPTOR_ERROR", error);
      co_return;
    }

    auto descriptors = co_await characteristic.GetDescriptorsForUuidAsync(
        descriptor_uuid, BluetoothCacheMode::Uncached);
    co_await ui_thread;
    if (!lifetime->load()) co_return;

    if (descriptors.Status() != GattCommunicationStatus::Success ||
        descriptors.Descriptors().Size() == 0) {
      result->Error("WRITE_DESCRIPTOR_ERROR", "Descriptor not found");
      co_return;
    }

    auto written = co_await descriptors.Descriptors().GetAt(0).WriteValueWithResultAsync(
        ToBuffer(value));
    auto status = written.Status();

    co_await ui_thread;
    if (!lifetime->load()) co_return;

    if (status != GattCommunicationStatus::Success) {
      result->Error("WRITE_DESCRIPTOR_ERROR", DescribeStatus(status));
      co_return;
    }
    result->Success();
  } catch (const winrt::hresult_error& error) {
    ReplyError(lifetime, ui_thread, std::move(result), "WRITE_DESCRIPTOR_ERROR",
               winrt::to_string(error.message()));
  } catch (...) {
    ReplyError(lifetime, ui_thread, std::move(result), "WRITE_DESCRIPTOR_ERROR",
               "Failed to write the descriptor");
  }
}

winrt::fire_and_forget GattConnectionManager::CreateBond(uint64_t address,
                                                         MethodResult result) {
  auto lifetime = alive_;
  auto ui_thread = ui_thread_;
  auto key = std::to_string(address);
  // The result is answered before the ceremony starts, so a failure after that
  // point goes out on the bond stream instead. Tracked, since a failure before
  // it still has to reach Dart.
  auto answered = false;

  try {
    auto device = co_await BluetoothLEDevice::FromBluetoothAddressAsync(address);
    co_await ui_thread;
    if (!lifetime->load()) co_return;

    if (!device) {
      result->Error("BOND_ERROR", "No peripheral with that address is in range");
      co_return;
    }

    auto information = co_await DeviceInformation::CreateFromIdAsync(device.DeviceId());
    co_await ui_thread;
    if (!lifetime->load()) co_return;

    auto pairing = information.Pairing();
    if (pairing.IsPaired()) {
      answered = true;
      result->Success();
      if (on_bond_) on_bond_(key, BondState::Bonded);
      co_return;
    }

    // Pairing is a request, the way Android's createBond is: it is answered
    // once the ceremony ends, and the outcome also goes out on the bond stream.
    answered = true;
    result->Success();
    if (on_bond_) on_bond_(key, BondState::Bonding);

    // Only the ceremony that needs no passkey is accepted. Anything else would
    // sit waiting on input this plugin has nowhere to ask for.
    auto custom = pairing.Custom();
    auto token = custom.PairingRequested(
        [](DeviceInformationCustomPairing const&,
           DevicePairingRequestedEventArgs const& args) {
          if (args.PairingKind() == DevicePairingKinds::ConfirmOnly) {
            args.Accept();
          }
        });

    auto paired = co_await custom.PairAsync(DevicePairingKinds::ConfirmOnly,
                                            DevicePairingProtectionLevel::None);
    custom.PairingRequested(token);
    auto status = paired.Status();

    co_await ui_thread;
    if (!lifetime->load()) co_return;

    auto bonded = status == DevicePairingResultStatus::Paired ||
                  status == DevicePairingResultStatus::AlreadyPaired;
    if (on_bond_) on_bond_(key, bonded ? BondState::Bonded : BondState::None);
    co_return;
  } catch (...) {
    // Answered below; a handler cannot co_await.
  }

  try {
    // The exception may have surfaced on the thread pool, and teardown may
    // have run while the ceremony was out.
    co_await ui_thread;
    if (!lifetime->load()) co_return;
    if (!answered) result->Error("BOND_ERROR", "Failed to pair with the device");
    if (on_bond_) on_bond_(key, BondState::None);
  } catch (...) {
    // An exception leaving here would take the process with it.
  }
}

winrt::fire_and_forget GattConnectionManager::RemoveBond(uint64_t address,
                                                         MethodResult result) {
  auto lifetime = alive_;
  auto ui_thread = ui_thread_;
  auto key = std::to_string(address);

  try {
    auto device = co_await BluetoothLEDevice::FromBluetoothAddressAsync(address);
    co_await ui_thread;
    if (!lifetime->load()) co_return;

    if (!device) {
      result->Error("BOND_ERROR", "No peripheral with that address is known");
      co_return;
    }

    auto information = co_await DeviceInformation::CreateFromIdAsync(device.DeviceId());
    auto unpaired = co_await information.Pairing().UnpairAsync();
    auto status = unpaired.Status();

    co_await ui_thread;
    if (!lifetime->load()) co_return;

    if (status != DeviceUnpairingResultStatus::Unpaired &&
        status != DeviceUnpairingResultStatus::AlreadyUnpaired) {
      result->Error("BOND_ERROR", "Failed to remove the bond");
      co_return;
    }
    result->Success();
    if (on_bond_) on_bond_(key, BondState::None);
  } catch (const winrt::hresult_error& error) {
    ReplyError(lifetime, ui_thread, std::move(result), "BOND_ERROR",
               winrt::to_string(error.message()));
  } catch (...) {
    ReplyError(lifetime, ui_thread, std::move(result), "BOND_ERROR",
               "Failed to remove the bond");
  }
}

winrt::fire_and_forget GattConnectionManager::GetBondState(
    uint64_t address, MethodResult result) {
  auto lifetime = alive_;
  auto ui_thread = ui_thread_;

  try {
    auto device = co_await BluetoothLEDevice::FromBluetoothAddressAsync(address);
    co_await ui_thread;
    if (!lifetime->load()) co_return;

    // A peripheral Windows has never seen cannot be paired with it.
    auto paired = device && device.DeviceInformation().Pairing().IsPaired();
    if (device) device.Close();
    result->Success(flutter::EncodableValue(
        static_cast<int>(paired ? BondState::Bonded : BondState::None)));
  } catch (const winrt::hresult_error& error) {
    ReplyError(lifetime, ui_thread, std::move(result), "BOND_ERROR",
               winrt::to_string(error.message()));
  } catch (...) {
    ReplyError(lifetime, ui_thread, std::move(result), "BOND_ERROR",
               "Failed to read the bond state");
  }
}

winrt::fire_and_forget GattConnectionManager::RequestMtu(uint64_t address,
                                                         MethodResult result) {
  auto lifetime = alive_;
  auto ui_thread = ui_thread_;
  auto key = std::to_string(address);

  try {
    auto* connection = Find(key);
    if (!connection || !connection->session) {
      result->Error("MTU_ERROR", "Device not connected");
      co_return;
    }
    auto session = connection->session;
    auto token = connection->token;

    // Windows negotiates the MTU on its own shortly after the link comes up.
    // Until then the session reports the default of 23, so wait briefly, once
    // per connection, rather than report a size that is about to change.
    for (int i = 0; i < 10 && !connection->mtu_settled && session.MaxPduSize() <= 23;
         i++) {
      co_await winrt::resume_after(std::chrono::milliseconds(100));
      co_await ui_thread;
      if (!lifetime->load()) co_return;
      // A reconnect while waiting replaces the session this one reads.
      connection = Find(key);
      if (!connection || connection->token != token) {
        result->Error("MTU_ERROR", "Device not connected");
        co_return;
      }
    }
    connection->mtu_settled = true;
    result->Success(flutter::EncodableValue(static_cast<int>(session.MaxPduSize())));
  } catch (const winrt::hresult_error& error) {
    ReplyError(lifetime, ui_thread, std::move(result), "MTU_ERROR",
               winrt::to_string(error.message()));
  } catch (...) {
    ReplyError(lifetime, ui_thread, std::move(result), "MTU_ERROR",
               "Failed to read the MTU");
  }
}

void GattConnectionManager::RequestConnectionPriority(uint64_t address,
                                                      int priority,
                                                      MethodResult result) {
  auto* connection = Find(std::to_string(address));
  if (!connection || !connection->device) {
    result->Error("CONNECTION_PRIORITY_ERROR", "Device not connected");
    return;
  }

#if defined(NTDDI_WIN10_CO)
  // Preferred connection parameters arrived with Windows 11.
  if (winrt::Windows::Foundation::Metadata::ApiInformation::IsMethodPresent(
          L"Windows.Devices.Bluetooth.BluetoothLEDevice",
          L"RequestPreferredConnectionParameters")) {
    try {
      // Android's CONNECTION_PRIORITY_BALANCED (0), HIGH (1) and LOW_POWER (2).
      auto parameters =
          priority == 1   ? BluetoothLEPreferredConnectionParameters::ThroughputOptimized()
          : priority == 2 ? BluetoothLEPreferredConnectionParameters::PowerOptimized()
                          : BluetoothLEPreferredConnectionParameters::Balanced();
      if (connection->connection_parameters) {
        connection->connection_parameters.Close();
        connection->connection_parameters = nullptr;
      }
      auto request =
          connection->device.RequestPreferredConnectionParameters(parameters);
      if (request.Status() !=
          BluetoothLEPreferredConnectionParametersRequestStatus::Success) {
        request.Close();
        result->Error("CONNECTION_PRIORITY_ERROR",
                      "Windows refused the connection parameters");
        return;
      }
      connection->connection_parameters = request;
      result->Success();
    } catch (const winrt::hresult_error& error) {
      result->Error("CONNECTION_PRIORITY_ERROR", winrt::to_string(error.message()));
    } catch (...) {
      result->Error("CONNECTION_PRIORITY_ERROR",
                    "Failed to request the connection priority");
    }
    return;
  }
#endif

  result->Error("unsupported",
                "requestConnectionPriority needs Windows 11 or later");
}

}  // namespace flutter_ble_central
