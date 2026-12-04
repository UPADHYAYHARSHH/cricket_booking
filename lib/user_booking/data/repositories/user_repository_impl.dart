import 'package:flutter/foundation.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';

abstract class UserRepository {
  Future<void> upsertUser({
    required String name,
    required String gender,
    required DateTime? dob,
    String? photoUrl,
    String? username,
  });

  Future<Map<String, dynamic>?> fetchUserProfile();
  Future<String?> uploadProfileImage(Uint8List imageBytes);
  Future<String?> getUserCity();
  Future<void> updateUserCity(String city);
  Future<bool> isUsernameAvailable(String username);
  Future<List<Map<String, dynamic>>> searchUsersByUsername(String query);
  
  // Location specific methods
  Future<Map<String, double>?> getUserLocation();
  Future<void> updateUserLocation(double lat, double lng);
  
  Future<void> updateNotificationSetting(bool enabled);
  Future<void> deleteUserAccount();
}

class UserRepositoryImpl implements UserRepository {
  final SupabaseClient supabase;

  UserRepositoryImpl(this.supabase);

  @override
  Future<void> upsertUser({
    required String name,
    required String gender,
    required DateTime? dob,
    String? photoUrl,
    String? username,
  }) async {
    final user = FirebaseAuth.instance.currentUser;

    if (user == null) {
      throw Exception("User not logged in");
    }

    debugPrint("[USER_REPO] Supabase URL: ${supabase.rest.url}");

    final data = {
      'id': user.uid,
      'name': name,
      'email': user.email,
      'gender': gender,
      'dob': dob?.toIso8601String(),
      'updated_at': DateTime.now().toIso8601String(),
    };

    if (photoUrl != null) {
      data['photo_url'] = photoUrl;
    }

    if (username != null && username.trim().isNotEmpty) {
      data['username'] = username.trim();
    }

    // Try direct upsert first (works with RLS disabled for Firebase Auth)
    try {
      await supabase.from('users').upsert(data);
      debugPrint("[USER_REPO] Direct profile upsert successful");
      return;
    } catch (directError) {
      debugPrint("[USER_REPO] Direct upsert failed: $directError, falling back to RPC");
    }

    // Fallback: Use SECURITY DEFINER RPC function to bypass RLS.
    try {
      await supabase.rpc('upsert_user_profile', params: {
        'p_id': user.uid,
        'p_name': name,
        'p_email': user.email ?? '',
        'p_gender': gender,
        'p_dob': dob?.toIso8601String(),
        'p_username': (username != null && username.trim().isNotEmpty)
            ? username.trim()
            : null,
        'p_photo_url': photoUrl,
      });

      return;
    } catch (rpcError) {
      debugPrint("[USER_REPO] RPC upsert_user_profile failed: $rpcError");
      final errorStr = rpcError.toString();
      if (errorStr.contains('PGRST202') || errorStr.contains('PGRST203')) {
        throw Exception(
          "The updated upsert_user_profile database function is missing or ambiguous. "
          "Please run the SQL in supabase/update_upsert_profile_rpc.sql in your Supabase SQL Editor to support photo updates.",
        );
      }
      throw Exception(
        "Failed to save profile: $rpcError",
      );
    }
  }

  @override
  Future<Map<String, dynamic>?> fetchUserProfile() async {
    final user = FirebaseAuth.instance.currentUser;
    debugPrint("[USER_REPO] Fetching profile for ID: ${user?.uid}");
    if (user == null) return null;

    try {
      final response = await supabase
          .rpc('get_user_profile', params: {'p_id': user.uid})
          .timeout(const Duration(seconds: 10));

      debugPrint("[USER_REPO] Profile Data Received: $response");
      return response as Map<String, dynamic>?;
    } catch (e) {
      debugPrint("[USER_REPO] Error in fetchUserProfile: $e");
      rethrow;
    }
  }

  @override
  Future<String?> uploadProfileImage(Uint8List imageBytes) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return null;

    final fileName = '${user.uid}_${DateTime.now().millisecondsSinceEpoch}.jpg';
    final path = 'profile_images/$fileName';
    final candidateBuckets = ['avatars', 'venue_media', 'profile_images'];

    Object? lastError;
    for (final bucket in candidateBuckets) {
      // 1. Try nested folder path
      try {
        debugPrint("[USER_REPO] Trying storage upload to '$bucket' at '$path'");
        await supabase.storage.from(bucket).uploadBinary(
              path,
              imageBytes,
              fileOptions: const FileOptions(
                contentType: 'image/jpeg',
                upsert: true,
              ),
            );

        final String publicUrl =
            supabase.storage.from(bucket).getPublicUrl(path);
        debugPrint("[USER_REPO] Upload successful to '$bucket': $publicUrl");
        return "$publicUrl?t=${DateTime.now().millisecondsSinceEpoch}";
      } catch (e) {
        debugPrint("[USER_REPO] Upload to '$bucket' with path '$path' failed: $e");
        lastError = e;
      }

      // 2. Try flat file path
      try {
        debugPrint("[USER_REPO] Trying storage upload to '$bucket' at '$fileName'");
        await supabase.storage.from(bucket).uploadBinary(
              fileName,
              imageBytes,
              fileOptions: const FileOptions(
                contentType: 'image/jpeg',
                upsert: true,
              ),
            );

        final String publicUrl =
            supabase.storage.from(bucket).getPublicUrl(fileName);
        debugPrint("[USER_REPO] Flat upload successful to '$bucket': $publicUrl");
        return "$publicUrl?t=${DateTime.now().millisecondsSinceEpoch}";
      } catch (e2) {
        debugPrint("[USER_REPO] Flat upload to '$bucket' failed: $e2");
        lastError = e2;
      }
    }

    debugPrint("Storage Upload Error: $lastError");
    throw Exception(
        "Failed to upload image. Please check storage bucket permissions: $lastError");
  }

  /// FETCH PERSISTED CITY FROM SUPABASE USERS TABLE (AND LOCAL CACHE)
  @override
  Future<String?> getUserCity() async {
    // 1. Try local cache first for instant load and offline support
    try {
      final prefs = await SharedPreferences.getInstance();
      final cachedCity = prefs.getString('user_city');
      if (cachedCity != null && cachedCity.isNotEmpty && cachedCity != 'Select Location') {
        return cachedCity;
      }
    } catch (e) {
      debugPrint("[USER_REPO] Local cache read error: $e");
    }

    // 2. Fallback to Supabase if not in local cache
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return null;

    String? dbCity;
    try {
      final data = await supabase
          .from('users')
          .select('city')
          .eq('id', user.uid)
          .maybeSingle()
          .timeout(const Duration(seconds: 5));
      dbCity = data?['city'] as String?;
    } catch (e) {
      debugPrint("[USER_REPO] Supabase city fetch error: $e");
    }

    if (dbCity == null || dbCity.trim().isEmpty || dbCity == 'Select Location') {
      try {
        final profile = await supabase
            .rpc('get_user_profile', params: {'p_id': user.uid})
            .timeout(const Duration(seconds: 5));
        if (profile is Map) {
          final rpcCity = profile['city'] as String?;
          if (rpcCity != null && rpcCity.trim().isNotEmpty && rpcCity != 'Select Location') {
            dbCity = rpcCity.trim();
          }
        }
      } catch (e) {
        debugPrint("[USER_REPO] Supabase RPC city fetch error: $e");
      }
    }

    if (dbCity != null && dbCity.trim().isNotEmpty && dbCity != 'Select Location') {
      try {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('user_city', dbCity.trim());
      } catch (e) {
        debugPrint("[USER_REPO] Local cache write error: $e");
      }
      return dbCity.trim();
    }

    return null;
  }

  /// SAVE OR UPDATE CITY IN SUPABASE USERS TABLE (AND LOCAL CACHE)
  @override
  Future<void> updateUserCity(String city) async {
    // 1. Save to local cache immediately
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('user_city', city);
    } catch (e) {
      debugPrint("[USER_REPO] Local cache write error: $e");
    }

    // 2. Save to Supabase using RPC to bypass RLS issues
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;

    try {
      await supabase.rpc('update_user_city', params: {
        'p_id': user.uid,
        'p_city': city,
      });
      debugPrint("[USER_REPO] Successfully saved city to Supabase DB via RPC");
    } catch (e) {
      debugPrint("[USER_REPO] Error updating city in Supabase: $e");
    }
  }

  /// FETCH PERSISTED LOCATION FROM SUPABASE (AND LOCAL CACHE)
  @override
  Future<Map<String, double>?> getUserLocation() async {
    // 1. Try local cache first
    try {
      final prefs = await SharedPreferences.getInstance();
      final lat = prefs.getDouble('user_lat');
      final lng = prefs.getDouble('user_lng');
      if (lat != null && lng != null) {
        return {'latitude': lat, 'longitude': lng};
      }
    } catch (e) {
      debugPrint("[USER_REPO] Local cache read error (location): $e");
    }

    // 2. Fallback to Supabase RPC
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return null;

    try {
      final data = await supabase
          .rpc('get_user_location', params: {'p_id': user.uid})
          .timeout(const Duration(seconds: 5));
      
      final dbLat = data?['latitude'] is num ? (data['latitude'] as num).toDouble() : null;
      final dbLng = data?['longitude'] is num ? (data['longitude'] as num).toDouble() : null;
      
      if (dbLat != null && dbLng != null) {
        final prefs = await SharedPreferences.getInstance();
        await prefs.setDouble('user_lat', dbLat);
        await prefs.setDouble('user_lng', dbLng);
        return {'latitude': dbLat, 'longitude': dbLng};
      }
    } catch (e) {
      debugPrint("[USER_REPO] Supabase location fetch error: $e");
    }
    return null;
  }

  /// SAVE LOCATION TO SUPABASE (AND LOCAL CACHE)
  @override
  Future<void> updateUserLocation(double lat, double lng) async {
    // 1. Save to local cache immediately
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble('user_lat', lat);
      await prefs.setDouble('user_lng', lng);
    } catch (e) {
      debugPrint("[USER_REPO] Local cache write error (location): $e");
    }

    // 2. Save to Supabase using RPC
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;

    try {
      await supabase.rpc('update_user_location', params: {
        'p_id': user.uid,
        'p_latitude': lat,
        'p_longitude': lng,
      });
      debugPrint("[USER_REPO] Successfully saved location to Supabase DB via RPC");
    } catch (e) {
      debugPrint("[USER_REPO] Error updating location in Supabase: $e");
    }
  }

  @override
  Future<bool> isUsernameAvailable(String username) async {
    final response = await supabase
        .from('users')
        .select('id')
        .eq('username', username)
        .maybeSingle();
    return response == null;
  }

  @override
  Future<List<Map<String, dynamic>>> searchUsersByUsername(String query) async {
    debugPrint(
        "[DEBUG] UserRepository: Executing Supabase search for username: '%$query%'");
    final response = await supabase
        .from('users')
        .select('id, name, username')
        .ilike('username', '%$query%')
        .limit(20);
    return List<Map<String, dynamic>>.from(response);
  }

  @override
  Future<void> updateNotificationSetting(bool enabled) async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) return;

    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('notifications_enabled', enabled);
    } catch (e) {
      debugPrint("[USER_REPO] Error updating SharedPreferences for notifications: $e");
    }

    // Direct update is blocked by RLS (users policy needs auth.email(),
    // but app signs in with Firebase Auth so anon client has no Supabase session).
    // Try direct first, fall back to SECURITY DEFINER RPC like upsertUser does.
    // NOTE: direct update may "succeed" with 0 rows when RLS filters everything,
    // so always try RPC too unless direct provably updated the row.
    try {
      final directRes = await supabase.from('users').update({
        'is_notification_enabled': enabled,
        'updated_at': DateTime.now().toIso8601String(),
      }).eq('id', user.uid).select('id');
      if (directRes is List && directRes.isNotEmpty) {
        debugPrint("[USER_REPO] Updated is_notification_enabled to $enabled in database (direct)");
        return;
      }
      debugPrint("[USER_REPO] Direct update affected 0 rows (RLS likely), trying RPC for uid=${user.uid} email=${user.email}");
    } catch (directError) {
      debugPrint("[USER_REPO] Direct notification update failed (RLS expected): $directError, trying RPC");
    }

    try {
      // Try v2 (p_id, p_enabled, p_email) first; fall back to v1 (p_id, p_enabled)
      // if the server still has the old function cached (PGRST202).
      dynamic rpcRes;
      try {
        rpcRes = await supabase.rpc('update_notification_setting', params: {
          'p_id': user.uid,
          'p_enabled': enabled,
          'p_email': user.email ?? '',
        });
      } catch (e) {
        final msg = '$e';
        if (msg.contains('PGRST202') || msg.contains('schema cache')) {
          debugPrint("[USER_REPO] v2 RPC not found, falling back to v1 (run v2 SQL to upgrade)");
          rpcRes = await supabase.rpc('update_notification_setting', params: {
            'p_id': user.uid,
            'p_enabled': enabled,
          });
        } else {
          rethrow;
        }
      }
      debugPrint("[USER_REPO] RPC update_notification_setting returned=$rpcRes for uid=${user.uid} email=${user.email}");
      final count = rpcRes is int ? rpcRes : int.tryParse('$rpcRes') ?? -1;
      if (count == 0) {
        throw Exception("RPC updated 0 rows for uid=${user.uid} email=${user.email}. Row id/email mismatch.");
      }
      debugPrint("[USER_REPO] Updated is_notification_enabled to $enabled via RPC");
    } catch (rpcError) {
      debugPrint("[USER_REPO] RPC update_notification_setting failed: $rpcError. Run supabase/update_notification_setting_rpc.sql v2 in SQL Editor.");
      throw Exception("DB sync failed: $rpcError");
    }
  }

  @override
  Future<void> deleteUserAccount() async {
    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      throw Exception("User not logged in");
    }

    final uid = user.uid;

    try {
      // 1. Delete associated data from Supabase atomically via RPC
      // This bypasses RLS constraints using SECURITY DEFINER and handles all FKs
      try {
        await supabase
            .rpc('delete_user_and_data', params: {'user_id_text': uid});
      } catch (e) {
        debugPrint('Supabase RPC delete error: $e');
        throw Exception('Database deletion failed: $e');
      }

      // 2. Delete from Firebase Auth
      await user.delete();

      // 4. Ensure sign out
      await FirebaseAuth.instance.signOut();
    } on FirebaseAuthException catch (e) {
      if (e.code == 'requires-recent-login') {
        throw Exception(
            'For security reasons, please log out and log back in before deleting your account.');
      }
      throw Exception('Failed to delete account: ${e.message}');
    } catch (e) {
      throw Exception('Failed to delete account data: $e');
    }
  }
}
