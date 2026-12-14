USE pawhome;
 -- PawHome Phase 4: MySQL 8 stored programs-- Run Phase 3 schema and sample-data script first.-- These programs use the Phase 3 table and column names.
 
DROP TRIGGER IF EXISTS trg_application_item_before_insert;
DROP TRIGGER IF EXISTS trg_application_before_update;
DROP PROCEDURE IF EXISTS cur_application_fee_report;
DROP PROCEDURE IF EXISTS cur_pet_rating_report;
DROP PROCEDURE IF EXISTS sp_application_financial_summary;
DROP PROCEDURE IF EXISTS sp_update_application_status;
DROP FUNCTION IF EXISTS fn_application_total_fee;
DROP FUNCTION IF EXISTS fn_pet_average_rating;
 
DELIMITER $$
 -- FUNCTION 1: Calculate an application's total after an eligible coupon.
CREATE FUNCTION fn_application_total_fee(p_application_id VARCHAR(12))
RETURNS DECIMAL(10,2)
READS SQL DATA
BEGIN
    DECLARE v_subtotal DECIMAL(10,2) DEFAULT 0.00;
    DECLARE v_discount DECIMAL(5,2) DEFAULT 0.00;
    DECLARE v_minimum DECIMAL(10,2) DEFAULT 0.00;
    DECLARE v_start DATE;
    DECLARE v_end DATE;
    DECLARE v_coupon_id VARCHAR(12);
 
    IF p_application_id IS NULL OR p_application_id = '' THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Application ID cannot be empty';
    END IF;
 
    IF NOT EXISTS (SELECT 1 FROM Application
                   WHERE Application_ID = p_application_id) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Application does not exist';
    END IF;
 
    SELECT COALESCE(SUM(Adoption_Fee), 0.00)
      INTO v_subtotal
      FROM Application_Item
     WHERE Application_ID = p_application_id;
 
    SELECT Coupon_ID INTO v_coupon_id
      FROM Application
     WHERE Application_ID = p_application_id;
 
    IF v_coupon_id IS NOT NULL THEN
        SELECT Discount, Minimum_Value, Validity_Start, Validity_End
          INTO v_discount, v_minimum, v_start, v_end
          FROM Coupon
         WHERE Coupon_ID = v_coupon_id;
 
        IF v_subtotal < v_minimum
           OR CURRENT_DATE() < v_start
           OR CURRENT_DATE() > v_end THEN
            SET v_discount = 0.00;
        END IF;
    END IF;
 
    RETURN ROUND(v_subtotal - (v_subtotal * v_discount / 100), 2);
END$$
 -- FUNCTION 2: Return a pet's average review rating (0 when not reviewed).
CREATE FUNCTION fn_pet_average_rating(p_pet_id VARCHAR(12))
RETURNS DECIMAL(3,2)
READS SQL DATA
BEGIN
    DECLARE v_average DECIMAL(3,2) DEFAULT 0.00;
 
    IF p_pet_id IS NULL OR p_pet_id = '' THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Pet ID cannot be empty';
    END IF;
 
    IF NOT EXISTS (SELECT 1 FROM Pet WHERE Pet_ID = p_pet_id) THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Pet does not exist';
    END IF;
 
    SELECT COALESCE(ROUND(AVG(Rating), 2), 0.00)
      INTO v_average
      FROM Review
     WHERE Pet_ID = p_pet_id;
 
    RETURN v_average;
END$$
 -- PROCEDURE 1: Return subtotal, coupon discount and final payable amount.
CREATE PROCEDURE sp_application_financial_summary(
    IN p_application_id VARCHAR(12),
    OUT p_subtotal DECIMAL(10,2),
    OUT p_discount_amount DECIMAL(10,2),
    OUT p_final_amount DECIMAL(10,2)
)
BEGIN
    DECLARE v_final DECIMAL(10,2) DEFAULT 0.00;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        SET p_subtotal = NULL;
        SET p_discount_amount = NULL;
        SET p_final_amount = NULL;
        RESIGNAL;
    END;
 
 IF p_application_id IS NULL OR p_application_id = '' THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Application ID is required';
    END IF;
 
    SELECT COALESCE(SUM(Adoption_Fee), 0.00)
      INTO p_subtotal
      FROM Application_Item
     WHERE Application_ID = p_application_id;
 
    SET v_final = fn_application_total_fee(p_application_id);
    SET p_final_amount = v_final;
    SET p_discount_amount = p_subtotal - p_final_amount;
END$$
 -- PROCEDURE 2: Update an application's workflow status safely.
CREATE PROCEDURE sp_update_application_status(
    IN p_application_id VARCHAR(12),
    IN p_new_status VARCHAR(25),
    OUT p_message VARCHAR(150)
)
BEGIN
    DECLARE v_exists INT DEFAULT 0;
 
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        SET p_message = 'Status update failed; see SQL error';
        RESIGNAL;
    END;
 
    SELECT COUNT(*) INTO v_exists
      FROM Application
     WHERE Application_ID = p_application_id;
 
    IF v_exists = 0 THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Application ID not found';
    END IF;
 
    IF p_new_status NOT IN
       ('Submitted','Under Review','Approved','Home Visit Scheduled','Completed','Rejected') THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Invalid application status';
    END IF;
 
    UPDATE Application
       SET Status = p_new_status
     WHERE Application_ID = p_application_id;
 
    SET p_message = CONCAT('Application ', p_application_id,
                           ' status set to ', p_new_status);
END$$
 -- CURSOR PROGRAM 1: Process every application one row at a time.
CREATE PROCEDURE cur_application_fee_report()
BEGIN
    DECLARE v_done INT DEFAULT 0;
    DECLARE v_application_id VARCHAR(12);
    DECLARE v_status VARCHAR(25);
    DECLARE v_total DECIMAL(10,2);
 
    DECLARE c_applications CURSOR FOR
        SELECT Application_ID, Status
          FROM Application
         ORDER BY Application_ID;
 
    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        RESIGNAL;
    END;
 
    DROP TEMPORARY TABLE IF EXISTS tmp_application_fee_report;
    CREATE TEMPORARY TABLE tmp_application_fee_report (
        Application_ID VARCHAR(12),
        Application_Status VARCHAR(25),
        Final_Fee DECIMAL(10,2)
    );
 
    OPEN c_applications;
    application_loop: LOOP
        FETCH c_applications INTO v_application_id, v_status;
        IF v_done = 1 THEN
            LEAVE application_loop;
        END IF;
 
        SET v_total = fn_application_total_fee(v_application_id);
        INSERT INTO tmp_application_fee_report
            VALUES (v_application_id, v_status, v_total);
    END LOOP;
    CLOSE c_applications;
 
    SELECT * FROM tmp_application_fee_report ORDER BY Application_ID;
END$$
 -- CURSOR PROGRAM 2: Process every pet and calculate its average rating.
CREATE PROCEDURE cur_pet_rating_report()
BEGIN
    DECLARE v_done INT DEFAULT 0;
    DECLARE v_pet_id VARCHAR(12);
    DECLARE v_pet_name VARCHAR(80);
    DECLARE v_average DECIMAL(3,2);
 
    DECLARE c_pets CURSOR FOR
        SELECT Pet_ID, Pet_Name
          FROM Pet
         ORDER BY Pet_ID;
 
    DECLARE CONTINUE HANDLER FOR NOT FOUND SET v_done = 1;
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        RESIGNAL;
    END;
 
    DROP TEMPORARY TABLE IF EXISTS tmp_pet_rating_report;
    CREATE TEMPORARY TABLE tmp_pet_rating_report (
        Pet_ID VARCHAR(12),
         Pet_Name VARCHAR(80),
        Average_Rating DECIMAL(3,2)
    );
 
    OPEN c_pets;
    pet_loop: LOOP
        FETCH c_pets INTO v_pet_id, v_pet_name;
        IF v_done = 1 THEN
            LEAVE pet_loop;
        END IF;
 
        SET v_average = fn_pet_average_rating(v_pet_id);
        INSERT INTO tmp_pet_rating_report
            VALUES (v_pet_id, v_pet_name, v_average);
    END LOOP;
    CLOSE c_pets;
 
    SELECT * FROM tmp_pet_rating_report ORDER BY Pet_ID;
END$$
 -- TRIGGER 1: Do not add an application item for a pet that is not available.
CREATE TRIGGER trg_application_item_before_insert
BEFORE INSERT ON Application_Item
FOR EACH ROW
BEGIN
    DECLARE v_pet_status VARCHAR(20);
 
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        RESIGNAL;
    END;
 
    SELECT Status INTO v_pet_status
      FROM Pet
     WHERE Pet_ID = NEW.Pet_ID
     ;
 
    IF v_pet_status <> 'Available' THEN
        SIGNAL SQLSTATE '45000'
            SET MESSAGE_TEXT = 'Only Available pets can be added to an application';
    END IF;
END$$
 -- TRIGGER 2: A case can be marked Completed only when all its pets are approved.
CREATE TRIGGER trg_application_before_update
BEFORE UPDATE ON Application
FOR EACH ROW
BEGIN
    DECLARE v_item_count INT DEFAULT 0;
    DECLARE v_unapproved_count INT DEFAULT 0;
 
    DECLARE EXIT HANDLER FOR SQLEXCEPTION
    BEGIN
        RESIGNAL;
    END;
 
    IF NEW.Status = 'Completed' AND OLD.Status <> 'Completed' THEN
        SELECT COUNT(*),
               COALESCE(SUM(CASE WHEN Approval_Status <> 'Approved'
                                 THEN 1 ELSE 0 END), 0)
          INTO v_item_count, v_unapproved_count
          FROM Application_Item
         WHERE Application_ID = OLD.Application_ID;
 
        IF v_item_count = 0 THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'An application needs at least one pet before completion';
        END IF;
 
        IF v_unapproved_count > 0 THEN
            SIGNAL SQLSTATE '45000'
                SET MESSAGE_TEXT = 'All pets must be approved before completion';
        END IF;
 
        UPDATE Pet p
        JOIN Application_Item ai ON ai.Pet_ID = p.Pet_ID
           SET p.Status = 'Adopted'
         WHERE ai.Application_ID = OLD.Application_ID;
    END IF;
END$$
 
DELIMITER ;
 -- DEMONSTRATION COMMANDS (run after creating all programs)-- Functions:-- SELECT fn_application_total_fee('APP001') AS Final_Fee;-- SELECT fn_pet_average_rating('PET004') AS Average_Rating;---- Procedures:-- CALL sp_application_financial_summary('APP001', @subtotal, @discount, @final);-- SELECT @subtotal AS Subtotal, @discount AS Discount, @final AS Final_Amount;-- CALL sp_update_application_status('APP002', 'Under Review', @message);-- SELECT @message AS Result;---- Cursor programs:-- CALL cur_application_fee_report();-- CALL cur_pet_rating_report();---- Trigger demonstration (use a transaction and ROLLBACK to preserve sample data):-- INSERT INTO Application_Item-- (Application_ID, Pet_ID, Adoption_Fee, Approval_Status, Interview_Date)-- VALUES ('APP002', 'PET003', 300.00, 'Pending', NULL);-- This should be rejected because PET003 is Reserved in the Phase 3 sample data.---- Completion-trigger demonstration:-- UPDATE Application SET Status = 'Completed' WHERE Application_ID = 'APP001';-- This should be rejected while APP001 has a Pending Application_Item.
 